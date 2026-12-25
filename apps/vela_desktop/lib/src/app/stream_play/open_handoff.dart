import 'package:vela_core/vela_core.dart';

import '../../media/stream_episode_match.dart' show StreamSegmentPart;
import '../../media/stream_rule_resolution.dart';
import '../stream_discovery/play_models.dart';
import '../stream_next_episode_prefetcher.dart';
import '../stream_open_budget.dart';
import 'play_models.dart';
import 'probe_coordinator.dart';

final class StreamPlayHandoff {
  StreamPlayHandoff(this.probes, this._leases);

  final StreamProbeCoordinator probes;
  final List<LeaseOwnership> _leases;
  StreamPlayRequest get request => probes.request;

  Future<StreamResolvedRequest> prepare(SourceItemRef candidate, AcquiredStreamPlay win) async {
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
      throw const ResolveFailure(StreamRuleResolutionStatus.cancelled);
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

  Future<StreamOpenAttemptResult> open(
    SourceItemRef candidate,
    StreamResolvedRequest resolved,
    StreamOpenTaskControl control,
  ) async {
    final result = await _openOne(candidate, resolved, control);
    if (resolved.payload case final _ResolvedStreamPlay play when !control.cancelled) {
      if (result.kind == StreamOpenAttemptKind.opened) {
        play.binding.recordPlayback();
        probes.report(play.binding, true);
      } else {
        _failOutput(
          play.binding,
          transient: result.shardFailure == StreamOpenShardFailure.unexpected,
        );
      }
    }
    return result;
  }

  void _failOutput(RuleCandidate binding, {bool transient = false}) {
    final previous = binding.match;
    if (previous == null) return;
    final roadIndex = previous.chapterSelection.roadIndex;
    // Prioritize one bounded in-place retry of the current stream before
    // cooling the road or switching away.
    if ((transient || binding.frameAtMs != null) &&
        binding.media != null &&
        binding.consumeInPlaceRetry(roadIndex)) {
      binding.cached = null;
      binding.retry = true;
      return;
    }
    binding.coolRoad(roadIndex);
    if (!binding.hasRemaining) {
      probes.report(binding, false, 'open_failed');
      return;
    }
    binding.failedMedia.add(binding.media!);
    binding.cached = null;
    binding.match = probes.probeFor(binding).selectRoad(previous, previous.fallbackChapterSelections.first);
    probes.matches[binding.candidate.key] = binding.match!;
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
    control.releaseAfterUnload(() async {
      if (!ownership.transferred) await ownership.release();
    });
    control.registerClose(() async {
      probes.notifyCancelled(binding);
      if (control.timedOut) _failOutput(binding);
    });
    if (control.cancelled) {
      await ownership.release();
      probes.notifyCancelled(binding);
      return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.outputInvalid);
    }
    final handoff = StreamPlayOpenHandoff(
      beginPlayerOpen: control.beginPlayerOpen,
      onBackendOpen: () {
        if (control.cancelled) return;
        binding.openedAtMs = probes.elapsedMs;
        binding.frameAtMs = null;
      },
      onFirstFrame: () {
        if (control.cancelled || binding.openedAtMs == null) return;
        ownership.mediaRoute?.confirmMediaLease();
        binding.frameAtMs ??= probes.elapsedMs;
      },
      identity: payload.identity,
      source: payload.candidate,
      request: payload.mediaRequest,
      release: ownership.release,
    );
    bool accepted;
    try {
      accepted = await request.open(handoff);
    } catch (_) {
      return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.unexpected);
    }
    if (!accepted || control.cancelled) {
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
  final RuleCandidate binding;
  final StreamIdentity identity;
  final MediaOpenRequest mediaRequest;
  final LeaseOwnership ownership;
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
