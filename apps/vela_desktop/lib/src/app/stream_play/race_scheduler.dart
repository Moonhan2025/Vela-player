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

Future<StreamOpenResult> openStreamPlayRequest(StreamPlayRequest request) async {
  final state = _OpenState(request, request.prefetcher?.take(request));
  StreamOpenResult? result;
  try {
    result = await state.open();
    final mapped = state.mapResult(result);
    final winner = state.probes.matches[result.openedSource?.key];
    if (mapped.opened && winner != null) {
      request.onWinner?.call(winner);
      request.prefetcher?.arm(request, winner.rule, selectedItem: winner.selectedItem);
    }
    return mapped;
  } finally {
    for (final b in state.probes.order) {
      if (b.watch.isRunning && !b.session.hasTransferredLease) state.probes.cancel(b);
    }
    await state.releaseUntransferred();
    state.closeUntransferredOwnedTransports();
  }
}

final class _OpenState {
  _OpenState(this.request, [PreparedStreamEpisode? prepared]) : probes = StreamProbeCoordinator(request) {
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
      final binding = RuleCandidate(request, rule, initial);
      if (prepared?.match.rule == rule) binding.cached = prepared;
      _bindings[initial.key] = binding;
      probes.order.add(binding);
    }
  }

  final StreamPlayRequest request;
  final StreamProbeCoordinator probes;
  final Map<SourceItemKey, RuleCandidate> _bindings = <SourceItemKey, RuleCandidate>{};
  final List<LeaseOwnership> _leases = <LeaseOwnership>[];
  late final _handoff = StreamPlayHandoff(probes, _leases);

  Future<StreamOpenResult> open() async {
    final candidates = <SourceItemRef>[for (final binding in probes.order) binding.candidate];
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
        open: _handoff.open,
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

  StreamOpenResult mapResult(StreamOpenResult result) {
    final opened = result.openedSource;
    if (result.outcome != StreamOpenOutcome.opened || opened == null) {
      return result;
    }
    final finalSource = probes.finalSourceFor(opened.key);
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

  Future<StreamProbeResult> _probe(SourceItemRef candidate, StreamOpenTaskControl control) async {
    final b = _bindings[candidate.key]!;
    // Give already cached responses one event turn to finish. A source
    // issuing a lease gets a short head start, never a slow HTTP probe.
    control.registerClose(() async {
      if (control.timedOut) probes.report(b, false, 'probeTimeout');
      probes.cancel(b);
    });
    final index = probes.order.indexOf(b);
    if (index > 0 && !probes.order.first.rule.requiresWebview) {
      final previous = probes.order[index - 1];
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
    probes.announce(b, '目录');
    StreamProbeResult result;
    try {
      final outcome = b.cached == null
          ? await probes.probeFor(b).runProbe(b, b.cancel)
          : StreamEpisodeProbeOutcome.matched(b.cached!.match);
      if (control.cancelled) return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
      b.match = outcome.match;
      result = outcome.probe;
    } catch (_) {
      result = const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport);
    }
    if (b.match != null) {
      probes.matches[candidate.key] = b.match!;
      request.onProbeMatch?.call(b.match!);
    } else if (!control.cancelled) {
      probes.report(b, false, result.businessFailure?.name ?? result.shardFailure?.name);
    }
    return result;
  }

  Future<AcquiredStreamPlay> _acquire(RuleCandidate b) async {
    final cancellation = b.cancel;
    final match = b.match!;
    ResolveFailure? failure;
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
        if (mode == StreamResolutionMode.automatic) probes.announce(b, '静态解析');
        b.sniff.start();
        final result = mode == StreamResolutionMode.staticOnly ? prepared! : await resolveStreamSelection(
          probes.probeFor(b), b, match, selection, cancellation,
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
          final leading = probes.order.where((other) => other != b && other.issue.isRunning && !other.issued.isCompleted).firstOrNull;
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
          failure ??= ResolveFailure(
            result.status,
            hint: _resolutionFailureHint(
              result.status,
              diagnosticCode: result.diagnosticCode,
              episodeNumber: request.work.episodeNumber,
            ),
          );
          if ((probes.order.length > 1 && result.status == StreamRuleResolutionStatus.timeout) ||
              code == 'challenge_window_closed' ||
              result.status == StreamRuleResolutionStatus.cancelled) {
            probes.report(b, false, code);
            throw failure;
          }
          break;
        }
        for (final grant in primary.candidates) {
          if (cancellation.isCancelled) break;
          if (b.failedMedia.contains(grant.mediaUri)) continue;
          probes.announce(b, '代理租约');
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
            final ownership = LeaseOwnership(issued, onTransferredReleased: b.session.closeOwnedOnce);
            if (cancellation.isCancelled) {
              await ownership.release();
              break;
            }
            _leases.add(ownership);
            b.media = grant.mediaUri;
            b.ownership = ownership;
            final selected = probes.probeFor(b).selectRoad(match, selection);
            b.match = selected;
            probes.matches[b.candidate.key] = selected;
            return (match: selected, binding: b, grant: grant, issued: issued, ownership: ownership);
          } catch (error) {
            b.failedMedia.add(grant.mediaUri);
            code = _leaseFailureCode(error);
            failure ??= ResolveFailure(StreamRuleResolutionStatus.transportFailure, hint: _leaseFailureHint(error));
          } finally {
            b.issue.stop();
            if (!b.issued.isCompleted) b.issued.complete();
          }
        }
        mode = result.afterLeaseRejection;
      }
      if (cancellation.isCancelled) throw const ResolveFailure(StreamRuleResolutionStatus.cancelled);
    }
    probes.report(b, false, code);
    throw failure ?? const ResolveFailure(StreamRuleResolutionStatus.noMedia);
  }

  Future<StreamResolvedRequest> _resolve(SourceItemRef candidate, StreamOpenTaskControl control) async {
    final b = _bindings[candidate.key]!;
    b.retry = false;
    b.resolution = control;
    control.registerClose(() async {
      if (control.timedOut) probes.report(b, false, 'resolveTimeout');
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
