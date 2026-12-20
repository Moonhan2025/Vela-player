import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_media_lease.dart';
import '../media/remote/auth/stream_range_lease.dart';
import '../media/remote/auth/stream_transport.dart';
import '../quality/windows_proxy_resolver.dart';
import '../media/stream_episode_match.dart' show StreamSegmentPart;
import '../media/stream_rule_adapter.dart' show CompiledStreamRule;
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import '../media/stream_source_health_store.dart';
import 'stream_next_episode_prefetcher.dart';
import 'stream_open_budget.dart';

export 'stream_next_episode_prefetcher.dart' show StreamNextEpisodePrefetcher;

import 'stream_discovery/play_models.dart';
export 'stream_discovery/play_models.dart';

@immutable
final class StreamPlayRequest extends StreamEpisodeProbeInput {
  StreamPlayRequest({
    required this.lifecycle,
    required Iterable<CompiledStreamRule> rules,
    required super.work,
    required super.episode,
    required this.open,
    super.manualRuleId,
    super.manualRoadName,
    super.manualRoadIndex,
    super.manualWorkKeyword,
    super.manualWorkIndex,
    super.manualWorkItem,
    super.onRoads,
    super.confirmedRuleId,
    this.onWinner,
    String? preferredRuleId,
    this.deferPlayerAttempt = false,
    this.automatic = false,
    this.isPlaying = false,
    super.httpClient,
    super.transport,
    super.addressPolicy,
    super.resolveProxyForTesting,
    this.leaseFactory,
    this.evidence,
    this.recovery,
    this.confirmation,
    this.onFeedback,
    this.awaitUnloadBarrier,
    this.onCancel,
    StreamOpenBudgetConfig budgetConfig = const StreamOpenBudgetConfig(),
    super.clock,
    this.webViewSniffer,
    super.webViewTimeout,
    super.onWebViewChallengeRequired,
    super.httpRequestTimeout,
    this.onStartupTiming,
    this.onResolutionPhase,
    this.onProbeMatch,
    this.onSourceAttempt,
    this.onWebViewSessionEnded,
    this.healthStore,
    this.prefetcher,
    super.next,
  }) : _interactiveBudget = budgetConfig,
       super(
         budgetConfig: (manualRuleId?.trim().isEmpty ?? true) &&
             rules.length == 1 && rules.single.requiresWebview
             ? budgetConfig.forAutomaticWebView() : budgetConfig,
         rules: (manualRuleId?.trim().isNotEmpty ?? false)
             ? rules
             : (healthStore ?? StreamSourceHealthStore.shared).rank(rules, (r) => r.document.id, preferredRuleId: preferredRuleId),
       );

  final void Function(StreamEpisodeProbeMatch)? onWinner;
  final StreamOpenBudgetConfig _interactiveBudget;
  final StreamOpenLifecycle lifecycle;
  final StreamPlayOpenCallback open;
  final bool deferPlayerAttempt;
  final bool automatic;
  final bool isPlaying;
  final StreamPlayLeaseFactory? leaseFactory;
  final StreamPlayEvidenceCallback? evidence;
  final StreamPlayRecoveryCallback? recovery;
  final StreamPlayConfirmCallback? confirmation;
  final StreamFeedbackCallback? onFeedback;
  final StreamUnloadBarrierCallback? awaitUnloadBarrier;
  final StreamPlayCancelCallback? onCancel;
  final StreamWebViewSniffer? webViewSniffer;
  final StreamStartupTimingCallback? onStartupTiming;
  final StreamResolutionTrace? onResolutionPhase;
  final void Function(StreamEpisodeProbeMatch)? onProbeMatch;
  final void Function(String name, int index, int total)? onSourceAttempt;
  final void Function(String sessionId)? onWebViewSessionEnded;
  final StreamSourceHealthStore? healthStore;
  final StreamNextEpisodePrefetcher? prefetcher;
}

Future<StreamOpenResult> openStreamPlayRequest(StreamPlayRequest request) async {
  final state = _OpenState(request, request.prefetcher?.take(request));
  StreamOpenResult? result;
  try {
    result = await state.open();
    final mapped = state.mapResult(result);
    final winner = state._matches[result.openedSource?.key];
    if (mapped.opened && winner != null) {
      request.onWinner?.call(winner);
      request.prefetcher?.arm(request, winner.rule, selectedItem: winner.selectedItem);
    }
    return mapped;
  } finally {
    for (final b in state._order) {
      if (b.watch.isRunning && !b.session.hasTransferredLease) state._cancel(b);
    }
    await state.releaseUntransferred();
    state.closeUntransferredOwnedTransports();
  }
}

final class _OpenState {
  _OpenState(this.request, [PreparedStreamEpisode? prepared]) {
    final manual = request.manualRuleId?.trim() ?? '';
    final rules = manual.isNotEmpty ? request.rules.where((r) => r.document.id == manual).toList() : request.rules.toList();
    if (prepared != null && rules.remove(prepared.match.rule)) rules.insert(0, prepared.match.rule);
    for (final rule in rules) {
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
      final binding = _RuleCandidate(request, rule, initial);
      if (prepared?.match.rule == rule) binding.cached = prepared;
      _bindings[initial.key] = binding;
      _order.add(binding);
    }
  }

  final StreamPlayRequest request;
  final Stopwatch _totalWatch = Stopwatch()..start();
  final Map<SourceItemKey, _RuleCandidate> _bindings = <SourceItemKey, _RuleCandidate>{};
  final List<_RuleCandidate> _order = <_RuleCandidate>[];
  final Map<SourceItemKey, StreamEpisodeProbeMatch> _matches = <SourceItemKey, StreamEpisodeProbeMatch>{};
  final List<_LeaseOwnership> _leases = <_LeaseOwnership>[];
  final Set<SourceItemKey> _cancelledKeys = <SourceItemKey>{};

  SourceItemRef? finalSourceFor(SourceItemKey initialKey) => _matches[initialKey]?.sourceRef;

  Future<StreamOpenResult> open() async {
    final candidates = <SourceItemRef>[for (final binding in _order) binding.candidate];
    final selection = SourceSelectionPolicy(identity: IdentityResolutionEngine(const <IdentityOverride>[]));
    final unloadBarrier = request.awaitUnloadBarrier;
    return openStreamWithBudget(
      lifecycle: request.lifecycle,
      intent: StreamOpenIntent(
        episode: request.episode,
        candidates: candidates,
        selection: selection,
        automatic: request.automatic,
        isPlaying: request.isPlaying,
      ),
      callbacks: StreamOpenCallbacks(
        probe: _probe,
        trackHttpSearch: true,
        immediatePhases: true,
        deferPlayerAttempt: request.deferPlayerAttempt,
        hasRemainingRoad: (c) => _bindings[c.key]!.retry,
        resolve: _resolve,
        open: _open,
        onFeedback: request.onFeedback,
        awaitUnloadBarrier: unloadBarrier == null
            ? null
            : (candidate) async {
                await unloadBarrier(finalSourceFor(candidate.key) ?? candidate);
              },
      ),
      config: request.budgetConfig,
    );
  }

  StreamOpenResult mapResult(StreamOpenResult result) {
    final opened = result.openedSource;
    if (result.outcome != StreamOpenOutcome.opened || opened == null) {
      return result;
    }
    final finalSource = finalSourceFor(opened.key);
    if (finalSource == null || finalSource.key == opened.key) return result;
    return StreamOpenResult(
      outcome: result.outcome,
      stats: result.stats,
      openedSource: finalSource,
      businessFailures: result.businessFailures,
      shardFailures: result.shardFailures,
      failureHint: result.failureHint,
    );
  }

  late final health = request.healthStore ?? StreamSourceHealthStore.shared;

  void _announce(_RuleCandidate b, String stage) {
    if (b.cancel.isCancelled) return;
    // A queued background probe must not overwrite the active native owner.
    if (!b.nativeTime.isRunning && stage != '代理租约' && stage != '准备播放' &&
        _order.any((other) => other.nativeTime.isRunning)) {
      return;
    }
    final doc = b.rule.document;
    final label = doc.name.trim().isEmpty ? doc.id : doc.name;
    request.onSourceAttempt?.call('$label · $stage', _order.indexOf(b) + 1, _order.length);
  }

  StreamEpisodeProbe _probeFor(_RuleCandidate b) {
    final inner = request.webViewSniffer;
    return StreamEpisodeProbe(request, inner == null ? null : _ExclusiveSniffer(inner, this, b));
  }

  void _cancel(_RuleCandidate b) {
    if (b.cancel.isCancelled) return;
    b.cancel.cancel();
    if (b.watch.isRunning) {
      _report(b, false, 'cancelled');
      _notifyCancelled(b);
    }
  }

  void _report(_RuleCandidate b, bool success, [String? error]) {
    if (!b.watch.isRunning) return;
    b.watch.stop();

    final id = b.rule.document.id;
    // A superseded request is not a failed source.
    if (error != 'cancelled' && !(error == 'noMedia' && b.rule.requiresWebview) &&
        error != 'webview_no_media' && error != 'browser_unavailable' &&
        error != kWebViewRuntimeMissingErrorCode) {
      final failure = switch (error) {
        'wrongWork' || 'wrongSeason' || 'wrongEpisode' || 'selectionRequired' => StreamSourceFailure.catalogMiss,
        'noMedia' || 'rejected' || 'parseFailed' || 'invalidRule' => StreamSourceFailure.rule,
        'open_failed' => StreamSourceFailure.playback,
        _ => StreamSourceFailure.network,
      };
      health.record(id, succeeded: success, elapsedMs: b.watch.elapsedMilliseconds, failure: failure);
    }
    try {
      request.onStartupTiming?.call(
        StreamStartupTimingRecord(
          ruleId: id,
          preloadedHit: b.cached != null || (b.match?.preloadedHit ?? false),
          chapterMs: b.cached == null ? b.match?.chapterMs ?? b.chapter.elapsedMilliseconds : 0,
          sniffMs: b.sniff.elapsedMilliseconds,
          leaseMs: b.issue.elapsedMilliseconds,
          totalMs: _totalWatch.elapsedMilliseconds,
          succeeded: success,
          sniffCode: b.sniffCode,
          failureCode: error,
        ),
      );
    } catch (_) {}
  }

  Future<StreamProbeResult> _probe(SourceItemRef candidate, StreamOpenTaskControl control) async {
    final b = _bindings[candidate.key]!;
    // Give already cached responses one event turn to finish. A source
    // issuing a lease gets a short head start, never a slow HTTP probe.
    control.registerClose(() async {
      if (control.timedOut) _report(b, false, 'probeTimeout');
      _cancel(b);
    });
    final index = _order.indexOf(b);
    if (index > 0 && !_order.first.rule.requiresWebview) {
      final previous = _order[index - 1];
      await Future.any([previous.admitted.future, b.cancel.whenCancelled]);
      await Future<void>.delayed(Duration.zero);
      if (previous.issue.isRunning && !previous.issued.isCompleted) {
        b.waitedForIssue = true;
        await Future.any([previous.issued.future, b.cancel.whenCancelled])
            .timeout(const Duration(milliseconds: 2500), onTimeout: () {});
      }
    }
    if (!b.admitted.isCompleted) b.admitted.complete();
    if (control.cancelled) return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
    b.directory = control;
    b.session.directoryControl = control;
    b.watch.start();
    _announce(b, '目录');
    StreamProbeResult result;
    try {
      final outcome = b.cached == null
          ? await _probeFor(b).runProbe(b, b.cancel)
          : StreamEpisodeProbeOutcome.matched(b.cached!.match);
      if (control.cancelled) return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
      b.match = outcome.match;
      result = outcome.probe;
    } catch (_) {
      result = const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport);
    }
    if (b.match != null) {
      _matches[candidate.key] = b.match!;
      request.onProbeMatch?.call(b.match!);
    } else if (!control.cancelled) {
      _report(b, false, result.businessFailure?.name ?? result.shardFailure?.name);
    }
    return result;
  }

  Future<_Acquired> _acquire(_RuleCandidate b) async {
    final cancellation = b.cancel;
    final match = b.match!;
    _ResolveFailure? failure;
    String? code;
    for (final selection in [match.chapterSelection, ...match.fallbackChapterSelections]) {
      // Each road gets one discovery and at most one recovery with the
      // failed grants excluded. A stale cache entry is consumed only once.
      final cached = b.cached;
      final prepared = cached != null && cached.lease.isValid &&
          selection == match.chapterSelection ? cached.result : null;
      StreamResolutionMode? mode = prepared == null
          ? StreamResolutionMode.automatic : StreamResolutionMode.staticOnly;
      while (mode != null && !cancellation.isCancelled) {
        if (!await b.resolution!.resumeStaticResolution()) break;
        if (mode == StreamResolutionMode.automatic) _announce(b, '静态解析');
        b.sniff.start();
        final result = mode == StreamResolutionMode.staticOnly ? prepared! : await resolveStreamSelection(
          _probeFor(b), b, match, selection, cancellation,
          mode: mode,
          onPhase: request.onResolutionPhase,
          excluded: b.failedMedia.map((uri) => uri.toString()).toSet(),
        );
        b.sniff.stop();
        b.sniffCode = result.diagnosticCode ?? b.sniffCode;
        if (cancellation.isCancelled) break;
        if (result.lease != null) {
          if (!await b.resolution!.resumeStaticResolution()) break;
          // Retain a validated, single-use grant without starting a second
          // proxy or asking the user for evidence until the player needs it.
          final leading = _order.where((other) => other != b && other.issue.isRunning && !other.issued.isCompleted).firstOrNull;
          if (leading != null && !b.waitedForIssue) {
            final headStart = const Duration(milliseconds: 2500) - leading.issue.elapsed;
            if (headStart > Duration.zero) {
              await Future.any([leading.issued.future, cancellation.whenCancelled]).timeout(headStart, onTimeout: () {});
            }
          }
          final prior = _leases.where((l) => !l.released.isCompleted).firstOrNull;
          if (prior != null && !cancellation.isCancelled) {
            await b.resolution!.waitForSlot(Future.any([prior.released.future, cancellation.whenCancelled]));
          }
          if (cancellation.isCancelled) break;
        }
        final primary = result.lease?.consume().grant;
        if (primary == null) {
          code = result.diagnosticCode ?? result.status.name;
          failure ??= _ResolveFailure(
            result.status,
            hint: _resolutionFailureHint(
              result.status,
              diagnosticCode: result.diagnosticCode,
              episodeNumber: request.work.episodeNumber,
            ),
          );
          if ((_order.length > 1 && result.status == StreamRuleResolutionStatus.timeout) ||
              code == 'challenge_window_closed' ||
              result.status == StreamRuleResolutionStatus.cancelled) {
            _report(b, false, code);
            throw failure;
          }
          break;
        }
        for (final grant in primary.candidates) {
          if (cancellation.isCancelled) break;
          if (b.failedMedia.contains(grant.mediaUri)) continue;
          _announce(b, '代理租约');
          b.issue.start();
          try {
            final factory = request.leaseFactory;
            final issued = factory == null
                ? await _defaultLeaseFactory(
                    grant,
                    transport: b.session.transport,
                    addressPolicy: request.addressPolicy,
                    cancellation: cancellation,
                    resolveProxyForTesting: request.resolveProxyForTesting,
                  )
                : await factory(
                    grant,
                    transport: b.session.transport,
                    addressPolicy: request.addressPolicy,
                    cancellation: cancellation,
                  );
            final ownership = _LeaseOwnership(issued, onTransferredReleased: b.session.closeOwnedOnce);
            if (cancellation.isCancelled) {
              await ownership.release();
              break;
            }
            _leases.add(ownership);
            b.media = grant.mediaUri;
            b.ownership = ownership;
            final selected = _probeFor(b).selectRoad(match, selection);
            b.match = selected;
            _matches[b.candidate.key] = selected;
            return (match: selected, binding: b, grant: grant, issued: issued, ownership: ownership);
          } catch (error) {
            b.failedMedia.add(grant.mediaUri);
            code = _leaseFailureCode(error);
            failure ??= _ResolveFailure(StreamRuleResolutionStatus.transportFailure, hint: _leaseFailureHint(error));
          } finally {
            b.issue.stop();
            if (!b.issued.isCompleted) b.issued.complete();
          }
        }
        mode = result.afterLeaseRejection;
      }
      if (cancellation.isCancelled) throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
    }
    _report(b, false, code);
    throw failure ?? const _ResolveFailure(StreamRuleResolutionStatus.noMedia);
  }

  Future<StreamResolvedRequest> _resolve(SourceItemRef candidate, StreamOpenTaskControl control) async {
    final b = _bindings[candidate.key]!;
    b.retry = false;
    b.resolution = control;
    control.registerClose(() async {
      if (control.timedOut) _report(b, false, 'resolveTimeout');
      _cancel(b);
      final lease = b.ownership;
      if (lease != null && !lease.transferred) await lease.release();
    });
    try {
      final win = await _acquire(b);
      _announce(b, '准备播放');
      return await _handoff(candidate, win);
    } catch (_) {
      if (!control.cancelled) _report(b, false, 'resolve_error');
      rethrow;
    }
  }

  Future<StreamResolvedRequest> _handoff(SourceItemRef candidate, _Acquired win) async {
    final (:match, :binding, :grant, :issued, :ownership) = win;
    final cancellation = binding.cancel;
    final evidenceContext = StreamPlayEvidenceContext(
      episode: request.episode,
      source: match.sourceRef,
      mediaUri: grant.mediaUri,
      mediaKind: grant.kind,
      ruleId: match.rule.document.id,
      workName: grant.workName,
      roadName: grant.roadName,
      chapterName: grant.chapterName,
      cancellation: cancellation,
    );
    var evidence = issued.evidence;
    if (!_hasUsableEvidence(evidence, grant, match.sourceRef)) {
      evidence = await _resolveEvidence(request.evidence, evidenceContext) ?? evidence;
    }
    if (!_hasUsableEvidence(evidence, grant, match.sourceRef)) {
      evidence = await _resolveEvidence(request.recovery, evidenceContext) ?? evidence;
    }
    if (!_hasUsableEvidence(evidence, grant, match.sourceRef)) {
      evidence = await _resolveEvidence(request.confirmation, evidenceContext) ?? evidence;
    }
    if (cancellation.isCancelled) {
      try {
        await ownership.release();
      } catch (_) {}
      throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
    }
    final identity = _buildIdentity(sourceRef: match.sourceRef, grant: grant, evidence: evidence);
    final mediaRequest = MediaOpenRequest(uri: issued.uri.toString());
    return StreamResolvedRequest(
      sourceKey: candidate.key,
      payload: _ResolvedStreamPlay(
        initialKey: candidate.key,
        candidate: match.sourceRef,
        binding: binding,
        identity: identity,
        mediaRequest: mediaRequest,
        ownership: ownership,
      ),
    );
  }

  Future<StreamPlayAssetEvidence?> _resolveEvidence(StreamPlayEvidenceCallback? callback, StreamPlayEvidenceContext context) async {
    if (callback == null || context.cancellation.isCancelled) return null;
    try {
      return await callback(context);
    } catch (_) {
      return null;
    }
  }

  Future<StreamOpenAttemptResult> _open(
    SourceItemRef candidate,
    StreamResolvedRequest resolved,
    StreamOpenTaskControl control,
  ) async {
    final result = await _openOne(candidate, resolved, control);
    if (resolved.payload case final _ResolvedStreamPlay play when !control.cancelled) {
      if (result.kind == StreamOpenAttemptKind.opened) {
        _report(play.binding, true);
      } else {
        _failOutput(play.binding);
      }
    }
    return result;
  }

  void _failOutput(_RuleCandidate binding) {
    if (!binding.hasRemaining) {
      _report(binding, false, 'open_failed');
      return;
    }
    binding.failedMedia.add(binding.media!);
    final previous = binding.match!;
    binding.cached = null;
    binding.match = _probeFor(binding).selectRoad(previous, previous.fallbackChapterSelections.first);
    binding.retry = true;
  }

  Future<StreamOpenAttemptResult> _openOne(
    SourceItemRef candidate,
    StreamResolvedRequest resolved,
    StreamOpenTaskControl control,
  ) async {
    final payload = resolved.payload;
    if (payload is! _ResolvedStreamPlay ||
        resolved.sourceKey != candidate.key ||
        payload.initialKey != candidate.key ||
        payload.candidate.key != payload.identity.sourceKey ||
        payload.candidate.kind != MediaSourceKind.communityExtension) {
      if (payload is _ResolvedStreamPlay) {
        await payload.ownership.release();
      }
      return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.outputInvalid);
    }
    final ownership = payload.ownership;
    final binding = payload.binding;
    control.registerClose(() async {
      if (!ownership.transferred) await ownership.release();

      _notifyCancelled(binding);
      if (control.timedOut) _failOutput(binding);
    });
    if (control.cancelled) {
      await ownership.release();
      _notifyCancelled(binding);
      return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.outputInvalid);
    }
    final handoff = StreamPlayOpenHandoff(
      beginPlayerOpen: control.beginPlayerOpen,
      identity: payload.identity,
      source: payload.candidate,
      request: payload.mediaRequest,
      release: ownership.release,
    );
    bool accepted;
    try {
      accepted = await request.open(handoff);
    } catch (_) {
      await ownership.release();
      return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.unexpected);
    }
    if (!accepted || control.cancelled) {
      await ownership.release();
      return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.outputInvalid);
    }
    ownership.transfer();
    binding.session.markLeaseTransferred();
    _leases.remove(ownership);
    return const StreamOpenAttemptResult.opened();
  }

  StreamIdentity _buildIdentity({
    required SourceItemRef sourceRef,
    required StreamMediaLeaseGrant grant,
    required StreamPlayAssetEvidence? evidence,
  }) {
    final assetRevision = _strongEtagRevision(evidence, grant, sourceRef) ?? _sourceRevision(evidence, sourceRef);
    final baseBinding = 'bind:${streamIdentityDigest('v1\u0000${_sourceSeed(sourceRef)}')}';
    final confirmed = evidence?.confirmedBindingRevision?.trim();
    final bindingRevision = confirmed == null || confirmed.isEmpty
        ? baseBinding
        : 'bind:${streamIdentityDigest('v1\u0000${_sourceSeed(sourceRef)}'
          '\u0000confirmed\u0000$confirmed')}';
    final part = request.work.segmentPart != StreamSegmentPart.none || request.work.segmentNumber != null
        ? 'segment:${request.work.segmentPart.name}:'
              '${request.work.segmentNumber ?? ''}'
        : null;
    return StreamIdentity(
      episode: request.episode,
      sourceKey: sourceRef.key,
      assetRevision: assetRevision,
      bindingRevision: bindingRevision,
      part: part,
      conflicted: evidence?.conflicted ?? false,
      revoked: evidence?.revoked ?? false,
    );
  }

  void _notifyCancelled(_RuleCandidate binding) {
    if (!_cancelledKeys.add(binding.candidate.key)) return;
    final source = finalSourceFor(binding.candidate.key) ?? binding.candidate;
    request.onCancel?.call(source);
  }

  Future<void> releaseUntransferred() async {
    final pending = _leases.where((ownership) => !ownership.transferred).toList(growable: false);
    for (final ownership in pending) {
      await ownership.release();
    }
    _leases.clear();
  }

  void closeUntransferredOwnedTransports() {
    for (final binding in _order) {
      if (!binding.session.hasTransferredLease) {
        binding.session.closeOwnedOnce();
      }
    }
  }
}

final class _RuleCandidate extends StreamProbeSource {
  final cancel = StreamRequestCancellation();
  final nativeTime = Stopwatch();
  final watch = Stopwatch(), sniff = Stopwatch(), issue = Stopwatch();
  StreamOpenTaskControl? directory, resolution;
  final admitted = Completer<void>(), issued = Completer<void>();
  final failedMedia = <Uri>{};
  Uri? media;
  bool retry = false, waitedForIssue = false;
  bool get hasRemaining => match?.fallbackChapterSelections.isNotEmpty ?? false;
  _LeaseOwnership? ownership;
  StreamEpisodeProbeMatch? match;
  PreparedStreamEpisode? cached;
  String? sniffCode;

  _RuleCandidate(super.request, super.rule, this.candidate);
  final SourceItemRef candidate;
}

final class _ResolvedStreamPlay {
  const _ResolvedStreamPlay({
    required this.initialKey,
    required this.candidate,
    required this.binding,
    required this.identity,
    required this.mediaRequest,
    required this.ownership,
  });

  final SourceItemKey initialKey;
  final SourceItemRef candidate;
  final _RuleCandidate binding;
  final StreamIdentity identity;
  final MediaOpenRequest mediaRequest;
  final _LeaseOwnership ownership;
}

final class _LeaseOwnership {
  _LeaseOwnership(this._lease, {required this.onTransferredReleased});

  final StreamPlayIssuedLease _lease;
  final void Function()? onTransferredReleased;
  bool _transferred = false;
  final released = Completer<void>();
  bool _released = false;
  bool _hookCalled = false;
  Future<void>? _releaseFuture;

  bool get transferred => _transferred;

  Future<void> release() {
    final existing = _releaseFuture;
    if (existing != null) return existing;
    final future = _release();
    _releaseFuture = future;
    return future;
  }

  Future<void> _release() async {
    _released = true;
    try {
      await _lease.release();
    } catch (_) {}
    released.complete();
    _fireHookIfNeeded();
  }

  void transfer() {
    _transferred = true;
    if (_released) _fireHookIfNeeded();
  }

  void _fireHookIfNeeded() {
    if (!_transferred || _hookCalled) return;
    _hookCalled = true;
    onTransferredReleased?.call();
  }
}

final class _ResolveFailure implements Exception, StreamOpenFailureHint {
  const _ResolveFailure(this.status, {this.hint});

  final StreamRuleResolutionStatus status;
  final String? hint;

  @override
  String get userHint => hint ?? '';

  @override
  String toString() => 'StreamPlayResolveFailure(${status.name})';
}

String _resolutionFailureHint(StreamRuleResolutionStatus status, {String? diagnosticCode, int? episodeNumber}) {
  if (diagnosticCode == 'challenge_window_closed') {
    return '人机验证未完成，请重试';
  }
  if (status == StreamRuleResolutionStatus.timeout &&
      diagnosticCode != null &&
      diagnosticCode.startsWith('webview_timeout:iframe:')) {
    final depth = int.tryParse(diagnosticCode.substring('webview_timeout:iframe:'.length));
    if (depth != null && depth > 0) {
      return '嗅探超时（已跟进 $depth 层嵌套页）';
    }
  }
  return switch (status) {
    StreamRuleResolutionStatus.timeout => '嗅探超时',
    StreamRuleResolutionStatus.challengeDetected => '人机验证未完成',
    StreamRuleResolutionStatus.siteBlocked => '站点拦截（403/503），请切换节点或换源',
    StreamRuleResolutionStatus.noWorkMatch => '片源未收录该番',
    StreamRuleResolutionStatus.noChapters => episodeNumber != null ? '未匹配到第$episodeNumber集' : '片源未匹配到章节',
    StreamRuleResolutionStatus.noMedia => '未嗅探到可用媒体',
    StreamRuleResolutionStatus.unsafeMedia => '媒体地址受限',
    StreamRuleResolutionStatus.httpError => '站点返回错误（403/503）',
    StreamRuleResolutionStatus.parseFailed => '响应解析失败',
    StreamRuleResolutionStatus.browserFailure => '浏览器执行失败',
    StreamRuleResolutionStatus.transportFailure => '网络请求失败',
    StreamRuleResolutionStatus.invalidRule => '规则无效',
    StreamRuleResolutionStatus.invalidSelection => '章节选择无效',
    StreamRuleResolutionStatus.cancelled => '',
    StreamRuleResolutionStatus.ok => '',
  };
}

String _leaseFailureCode(Object error) {
  if (error is StreamMediaLeaseException) {
    final detail = error.detailCode?.trim();
    if (detail != null && detail.isNotEmpty) return 'hls:$detail';
    return 'hls:${error.error.name}';
  }
  if (error is StreamRangeLeaseException) {
    return 'mp4:${error.reason.name}';
  }
  return 'lease_error';
}

String _leaseFailureHint(Object error) {
  if (error is StreamMediaLeaseException) {
    final detail = error.detailCode ?? '';
    if (detail.startsWith('http:403')) return '拉流 403 防盗链拒绝';
    if (detail.startsWith('http:')) return '流媒体上游拒绝';
    if (detail.startsWith('playlist:')) return '播放列表格式不支持';
    return switch (error.error) {
      StreamMediaLeaseError.upstreamTimeout => '拉流超时',
      StreamMediaLeaseError.unsupportedEncryption => '流媒体加密不受支持',
      StreamMediaLeaseError.crossOriginReference => '流媒体跨域受限',
      StreamMediaLeaseError.upstreamContentType => '播放列表格式不支持',
      StreamMediaLeaseError.upstreamFailed => '流媒体上游拒绝',
      StreamMediaLeaseError.sourceRejected => '播放源被拒绝',
      _ => '流媒体租约失败',
    };
  }
  if (error is StreamRangeLeaseException) {
    return switch (error.reason) {
      StreamRangeLeaseError.upstreamRejected => '拉流 403 防盗链拒绝',
      StreamRangeLeaseError.timeout => '拉流超时',
      StreamRangeLeaseError.blockedAddress ||
      StreamRangeLeaseError.blockedHeader ||
      StreamRangeLeaseError.forbiddenRequest => '媒体地址或请求头被拒绝',
      StreamRangeLeaseError.entityChanged || StreamRangeLeaseError.protocolError || StreamRangeLeaseError.shortRead => '媒体分片响应异常',
      _ => '固定媒体租约失败',
    };
  }
  return '';
}

bool _hasUsableEvidence(StreamPlayAssetEvidence? evidence, StreamMediaLeaseGrant grant, SourceItemRef sourceRef) =>
    _strongEtagRevision(evidence, grant, sourceRef) != null ||
    _sourceRevision(evidence, sourceRef) != null ||
    (evidence?.confirmedBindingRevision?.trim().isNotEmpty ?? false) ||
    (evidence?.revoked ?? false) ||
    (evidence?.conflicted ?? false);

String? _strongEtagRevision(StreamPlayAssetEvidence? evidence, StreamMediaLeaseGrant grant, SourceItemRef sourceRef) {
  if (evidence == null) return null;
  final etag = _normalizeStrongEtag(evidence.strongEtag);
  if (etag == null) return null;
  final originText = evidence.etagOrigin?.trim();
  final resourcePath = evidence.etagResourcePath?.trim();
  if (originText == null || originText.isEmpty) return null;
  if (resourcePath == null || resourcePath.isEmpty) return null;
  final mediaOrigin = _canonicalOrigin(grant.mediaUri);
  final evidenceOrigin = _canonicalOriginText(originText);
  if (mediaOrigin == null || evidenceOrigin == null) return null;
  if (mediaOrigin != evidenceOrigin) return null;
  if (grant.mediaUri.path != resourcePath) return null;
  final seed = <String>[_sourceSeed(sourceRef), mediaOrigin, grant.mediaUri.path, etag].join('\u0000');
  return 'etag:${streamIdentityDigest(seed)}';
}

String? _sourceRevision(StreamPlayAssetEvidence? evidence, SourceItemRef sourceRef) {
  final value = evidence?.sourceRevision?.trim();
  if (value == null || value.isEmpty) return null;
  return 'src:${streamIdentityDigest('${_sourceSeed(sourceRef)}\u0000$value')}';
}

String _sourceSeed(SourceItemRef sourceRef) => '${sourceRef.endpointId}\u0000${sourceRef.providerItemId}';

String? _normalizeStrongEtag(String? raw) {
  if (raw == null) return null;
  final value = raw.trim();
  if (value.length < 2 || value.startsWith('W/') || value.startsWith('w/') || !value.startsWith('"') || !value.endsWith('"')) {
    return null;
  }
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) return null;
  return value;
}

String? _canonicalOrigin(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return null;
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return null;
  final defaultPort = scheme == 'https' ? 443 : 80;
  final port = uri.hasPort ? uri.port : defaultPort;
  if (port <= 0 || port > 65535) return null;
  return port == defaultPort ? '$scheme://$host' : '$scheme://$host:$port';
}

String? _canonicalOriginText(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return null;
  return _canonicalOrigin(uri);
}

Future<StreamPlayIssuedLease> _defaultLeaseFactory(
  StreamMediaLeaseGrant grant, {
  required StreamTransport transport,
  required StreamAddressPolicy addressPolicy,
  required StreamRequestCancellation cancellation,
  Future<ResolvedProxy> Function()? resolveProxyForTesting,
}) async {
  final publicCdn = !(addressPolicy.isLoopbackTest && grant.mediaUri.scheme.toLowerCase() == 'http');
  final mediaTransport = StreamTransport(
    allowedHosts: publicCdn ? const <String>{} : <String>{grant.mediaUri.host},
    addressPolicy: addressPolicy,
    hostPolicy: publicCdn ? StreamTransportHostPolicy.publicHttpsMediaOnly : StreamTransportHostPolicy.explicitAllowlist,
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

// A second rule can still succeed statically while a page is being sniffed.
// Neither a probe capture nor a resolver may open a second native session.
final class _ExclusiveSniffer extends StreamWebViewSniffer implements BudgetedWebViewSniffer {
  _ExclusiveSniffer(this.inner, this.owner, this.source);
  // The native host is shared across playback generations.
  static Future<void>? _webTail;
  final _OpenState owner;
  final _RuleCandidate source;
  Completer<void>? _stopped;
  final StreamWebViewSniffer inner;
  String? active;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired => inner.challengeRequired;
  @override
  Stream<String> get challengeWindowClosed => inner.challengeWindowClosed;
  @override
  Future<bool> showChallengeWindow(String id) => inner.showChallengeWindow(id);
  @override
  Future<void> hideChallengeWindow(String id) => inner.hideChallengeWindow(id);
  @override
  Future<void> cancelSession(String id) async {
    final stopped = _stopped;
    if (stopped == null || stopped.isCompleted || active != id) return;
    try {
      if (_started) await inner.cancelSession(id).timeout(const Duration(milliseconds: 400));
    } finally {
      if (!stopped.isCompleted) stopped.complete();
    }
  }

  bool _started = false;

  // Queue only native operations. HTTP probes and static extraction remain
  // concurrent, and time spent waiting does not consume the native deadline.
  Future<T> _run<T>(String id, Future<T> Function(int, int) start, T timeout) async {
    final stopped = _stopped = Completer<void>();
    active = id;
    final previous = _webTail;
    final released = Completer<void>();
    _webTail = released.future;
    StreamSubscription<String>? shown;
    if (previous != null) owner._announce(source, '排队');
    final control = source.resolution;
    try {
      control?.enterNativeResolution();
      if (previous != null) {
        await (control ?? source.directory)!.waitForSlot(previous);
      }
      if (source.cancel.isCancelled || stopped.isCompleted) return timeout;
      final interactive = owner._order.length == 1 ? owner.request._interactiveBudget : null;
      final budget = (control ?? source.directory)!.browserBudget(
        owner.request.webViewTimeout,
        competing: owner._order.any((other) => other != source &&
            !other.cancel.isCancelled && other.watch.isRunning),
        interactive: interactive,
      );
      final remaining = budget.active;
      if (remaining <= Duration.zero) return timeout;
      final channel = inner;
      if (interactive != null) {
        shown = channel.challengeWindowShown.listen((session) {
          if (session == id && active == id && !stopped.isCompleted) {
            (control ?? source.directory)?.allowVerification(interactive);
          }
        });
      }
      _started = true;
      source.nativeTime.start();
      owner._announce(source, source.resolution == null ? '目录抓页' : '嗅探');
      final running = Future.any([
        start(remaining.inMilliseconds.clamp(1, 600000), budget.verification.inMilliseconds.clamp(1, 600000)),
        stopped.future.then((_) => timeout),
      ]);
      // Stage/total cancellation is authoritative. Only a shorter caller
      // limit or a competing source needs an earlier native cancellation.
      if (!budget.shorter) {
        return await running;
      }
      return await running.timeout(
        remaining,
        onTimeout: () async {
          try {
            await cancelSession(id);
          } catch (_) {}
          return timeout;
        },
      );
    } finally {
      unawaited(shown?.cancel());
      source.nativeTime.stop();
      _started = false;
      active = null;
      if (identical(_webTail, released.future)) _webTail = null;
      released.complete();
      owner.request.onWebViewSessionEnded?.call(id);
    }
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest r) => _run(
    r.sessionId,
    (activeMs, verificationMs) => inner.sniff(
      WebViewSniffRequest(
        sessionId: r.sessionId,
        url: r.url,
        headers: r.headers,
        excludedUrls: r.excludedUrls,
        interactiveChallengeAllowed: r.interactiveChallengeAllowed,
        timeoutMs: activeMs,
        verificationTimeoutMs: verificationMs,
      ),
    ),
    const WebViewSniffResult.error(errorCode: 'timeout'),
  );

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest r) => _run(
    r.sessionId,
    (activeMs, verificationMs) => inner.capturePage(
      WebViewPageRequest(
        sessionId: r.sessionId,
        url: r.url,
        headers: r.headers,
        interactiveChallengeAllowed: r.interactiveChallengeAllowed,
        timeoutMs: activeMs,
        verificationTimeoutMs: verificationMs,
      ),
    ),
    const WebViewPageResult.error(errorCode: 'timeout'),
  );
}

typedef _Acquired = ({
  StreamEpisodeProbeMatch match,
  _RuleCandidate binding,
  StreamMediaLeaseGrant grant,
  StreamPlayIssuedLease issued,
  _LeaseOwnership ownership,
});
