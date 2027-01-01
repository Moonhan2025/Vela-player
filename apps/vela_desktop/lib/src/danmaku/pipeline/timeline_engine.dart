import 'dart:collection';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku_parser.dart';
import '../danmaku_timeline_phase.dart';
import 'pipeline_models.dart';

typedef _Highlight = ({DanmakuBurstPeak peak, HighlightKind kind});

/// The synchronous query reads the published list directly. Rebuilds only
/// transfer the job snapshot to a worker, never the live pipeline.
mixin TimelineEngine on PipelineSession {
  DanmakuFilterConfig _filterConfig = const DanmakuFilterConfig();
  List<DanmakuComment> _mergedComments = const <DanmakuComment>[];
  Map<String, int> _mergeCountsById = const <String, int>{};
  Set<String> _formattedBurstIds = const <String>{};
  Map<String, DanmakuAlignmentResult> _alignmentResults = const {};
  List<DanmakuDensityBucket> _densityBuckets = const <DanmakuDensityBucket>[];
  List<DanmakuBurstItem> _burstItems = const [];
  List<DanmakuBurstPeak> _burstPeaks = const [];
  List<_Highlight> _highlightPeaks = const [];
  Duration _mediaDuration = Duration.zero;
  int _heatmapSegments = 120;
  int _timelineRevision = 0;
  final _timelineChanges = ValueNotifier<int>(0);
  int _seekRevision = 0;
  double _playbackRate = 1;
  Duration? Function()? _hiddenPosition;
  int _debugTimelineRebuildCount = 0;
  int _buildRevision = 0;

  List<DanmakuDensityBucket> get currentDensityBuckets => _densityBuckets;

  List<DanmakuBurstPeak> get currentBurstPeaks => _burstPeaks;

  /// Classified highlights have a stricter floor than the existing HUD's
  /// burst markers. Both are computed from the same published buckets.
  List<({DanmakuBurstPeak peak, HighlightKind kind})> get currentHighlightPeaks => _highlightPeaks;

  DanmakuFilterConfig get filterConfig => _filterConfig;

  int get timelineRevision => _timelineRevision;
  Listenable get timelineChanges => _timelineChanges;

  Map<String, DanmakuAlignmentResult> get alignmentResults => _alignmentResults;
  int get seekRevision => _seekRevision;
  double get playbackRate => _playbackRate;

  List<DanmakuComment> get mergedComments => _mergedComments;

  int mergeCountFor(String commentId) => _mergeCountsById[commentId] ?? 1;
  bool hasFormattedBurst(String commentId) => _formattedBurstIds.contains(commentId);

  void markPlaybackSeek() {
    _seekRevision++;
    // Paused playback has no frame tick. Notify once without republishing.
    DanmakuTimelinePhase.resetPublished(_mergedComments);
    if (!disposed) _timelineChanges.value++;
  }

  void bindHiddenPosition(Duration? Function() read) => _hiddenPosition = read;

  /// Standalone callers can supply the media position of a hidden rate change.
  void setPlaybackRate(double rate, {Duration? position}) {
    if (!rate.isFinite || rate <= 0 || rate == _playbackRate) return;
    DanmakuTimelinePhase.changeRate(_mergedComments, rate, position,
        _filterConfig.followPlaybackSpeed ? null : _hiddenPosition);
    _playbackRate = rate;
  }

  int get totalMergedCount => _mergedComments.length;

  @visibleForTesting
  int get debugTimelineRebuildCount => _debugTimelineRebuildCount;

  void updateMediaDuration(Duration duration) {
    if (duration <= Duration.zero || duration == _mediaDuration) return;
    _mediaDuration = duration;
    _recomputeHeatmap();
    _bumpTimelineRevision();
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) {
    final (start, end) = _windowRange(position, lookbehind, lookahead);
    if (start >= end) return const <DanmakuComment>[];
    return _mergedComments.sublist(start, end);
  }

  /// Borrow only for this frame. Keeping the view alive also keeps the entire
  /// immutable episode snapshot alive. Use [queryWindow] for an owned copy.
  List<DanmakuComment> queryWindowView(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) {
    final (start, end) = _windowRange(position, lookbehind, lookahead);
    if (start >= end) return const <DanmakuComment>[];
    return UnmodifiableListView(_mergedComments.getRange(start, end));
  }

  (int, int) _windowRange(Duration position, Duration lookbehind, Duration lookahead) {
    if (_mergedComments.isEmpty) return (0, 0);
    return (
      _lowerBound(_mergedComments, position - lookbehind),
      _upperBound(_mergedComments, position + lookahead),
    );
  }

  void _recomputeHeatmap() {
    _densityBuckets = DanmakuParser.computeHeatmapBuckets(
      _mergedComments,
      duration: _mediaDuration,
      segments: _heatmapSegments,
      burstCounts: {for (final id in _formattedBurstIds) id: _mergeCountsById[id]!},
    );
    _burstPeaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: _densityBuckets,
      bursts: _burstItems,
    );
    _highlightPeaks = detectHighlightPeaks(buckets: _densityBuckets, bursts: _burstItems);
  }

  static int _lowerBound(List<DanmakuComment> list, Duration target) {
    var lo = 0;
    var hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].timestamp < target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  static int _upperBound(List<DanmakuComment> list, Duration target) {
    var lo = 0;
    var hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].timestamp <= target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void _bumpTimelineRevision() {
    _timelineRevision++;
    if (!disposed) _timelineChanges.value++;
  }
}

extension TimelinePublication on TimelineEngine {
  Duration get mediaDuration => _mediaDuration;
  set mediaDuration(Duration value) => _mediaDuration = value;
  set heatmapSegments(int value) => _heatmapSegments = value;
  set activeFilter(DanmakuFilterConfig config) {
    if (config.followPlaybackSpeed != _filterConfig.followPlaybackSpeed) {
      DanmakuTimelinePhase.resetPublished(_mergedComments);
    }
    _filterConfig = config;
  }
  void bumpTimelineRevision() => _bumpTimelineRevision();
  void disposeTimeline() {
    _hiddenPosition = null;
    _timelineChanges.dispose();
  }

  void clearPublishedTimeline() {
    _mergedComments = const <DanmakuComment>[];
    _mergeCountsById = const <String, int>{};
    _formattedBurstIds = const {};
    _alignmentResults = const {};
    _densityBuckets = const <DanmakuDensityBucket>[];
    _burstItems = const [];
    _burstPeaks = const [];
    _highlightPeaks = const [];
    _bumpTimelineRevision();
    emitSources();
  }

  Future<void> rebuildMergedTimeline({bool alignSources = true}) async {
    final revision = ++_buildRevision;
    final session = sessionGeneration;
    _debugTimelineRebuildCount++;
    final job = _TimelineJob(
      {
        for (final e in sourceEntries)
          e.key: DanmakuSourceBucket(info: e.value.info, rawComments: e.value.rawComments)
            ..manualOffsetMs = e.value.manualOffsetMs
            ..manualEnabled = e.value.manualEnabled,
      },
      _filterConfig,
      blockRuleStore?.current ?? DanmakuBlockListConfig.defaults,
      alignSources,
      _mediaDuration,
      _heatmapSegments,
    );
    final result = largePool ? await job.runDetached() : job.build();
    if (disposed || revision != _buildRevision || session != sessionGeneration) {
      return;
    }
    if (alignSources) {
      _alignmentResults = result.alignment;
      for (final info in result.infos) {
        source(info.sourceId)?.info = info;
      }
    }
    _mergedComments = result.comments;
    _mergeCountsById = result.counts;
    _formattedBurstIds = result.formatted;
    _burstItems = result.bursts;
    _densityBuckets = result.buckets;
    _burstPeaks = result.peaks;
    _highlightPeaks = result.highlights;
    if (job.duration != _mediaDuration) _recomputeHeatmap();
    _bumpTimelineRevision();
  }

  bool get largePool =>
      sourceBuckets.fold<int>(0, (sum, bucket) => sum + bucket.rawComments.length) >= 5000;
}

typedef _TimelineResult = ({
  List<DanmakuComment> comments,
  List<DanmakuSourceInfo> infos,
  Map<String, DanmakuAlignmentResult> alignment,
  Map<String, int> counts,
  Set<String> formatted,
  List<DanmakuBurstItem> bursts,
  List<DanmakuDensityBucket> buckets,
  List<DanmakuBurstPeak> peaks,
  List<_Highlight> highlights,
});

/// Contains only Dart values. Never capture the pipeline, client or notifiers.
final class _TimelineJob {
  _TimelineJob(
    this._sources,
    this._filterConfig,
    this.rules,
    this.alignSources,
    this.duration,
    this.segments,
  );
  final Map<String, DanmakuSourceBucket> _sources;
  final DanmakuFilterConfig _filterConfig;
  final DanmakuBlockListConfig rules;
  final bool alignSources;
  final Duration duration;
  final int segments;
  Map<String, DanmakuAlignmentResult> _alignmentResults = const {};

  Future<_TimelineResult> runDetached() => Isolate.run(build);

  _TimelineResult build() {
    if (alignSources) _updateSourceAlignment();
    final combined = <DanmakuComment>[];
    String displayText(String raw) => DanmakuTextConverter.convert(raw, _filterConfig.scriptMode);
    DanmakuComment displayed(DanmakuComment c) {
      final text = displayText(c.text);
      if (text == c.text) return c;
      return DanmakuComment(
        id: c.id,
        sourceId: c.sourceId,
        timestamp: c.timestamp,
        text: text,
        mode: c.mode,
        colorArgb: c.colorArgb,
        fontSize: c.fontSize,
        isSelf: c.isSelf,
      );
    }

    final matcher = DanmakuBlockMatcher.compile(
      config: rules,
      legacyBlockedKeywords: _filterConfig.blockedKeywords,
    );

    for (final bucket in _sources.values) {
      if (!bucket.info.enabled) continue;
      final offset = bucket.info.offset;
      for (final c in bucket.rawComments) {
        if (!_isModeAllowed(c.mode)) continue;
        if (!_filterConfig.showColored && c.colorArgb != 0xFFFFFFFF) continue;
        if (matcher.isBlocked(c.text, convertedText: displayText(c.text))) {
          continue;
        }
        final shifted = c.timestamp + offset;
        if (shifted < Duration.zero) continue;
        combined.add(
          offset == Duration.zero
              ? c
              : DanmakuComment(
                  id: c.id,
                  sourceId: c.sourceId,
                  timestamp: shifted,
                  text: c.text,
                  mode: c.mode,
                  colorArgb: c.colorArgb,
                  fontSize: c.fontSize,
                  isSelf: c.isSelf,
                ),
        );
      }
    }

    final burstCounts = <String, int>{};
    final burstItems = <DanmakuBurstItem>[];
    final display = _filterConfig.burstClusterEnabled
        ? _clusterBursts(combined, burstCounts, burstItems)
        : combined;

    for (var i = 0; i < burstItems.length; i++) {
      final item = burstItems[i];
      burstItems[i] = item.copyWith(displayText: displayText(item.displayText));
    }
    display.sort((a, b) => a.timestamp.compareTo(b.timestamp));

    final deduped = DanmakuDeduplicator.deduplicate(
      display,
      strength: _filterConfig.effectiveDedupStrength,
    );

    final buckets = DanmakuParser.computeHeatmapBuckets(
      deduped.comments,
      duration: duration,
      segments: segments,
      burstCounts: burstCounts,
    );
    return (
      comments: List<DanmakuComment>.unmodifiable(
        deduped.comments.indexed.map((entry) {
          final row = displayed(entry.$2);
          return entry.$1 == 0
              ? DanmakuTimelinePhase.publishHead(row, deduped.comments.length)
              : row;
        }),
      ),
      infos: List<DanmakuSourceInfo>.unmodifiable(_sources.values.map((e) => e.info)),
      alignment: _alignmentResults,
      counts: Map<String, int>.unmodifiable({...deduped.mergeCountsById, ...burstCounts}),
      formatted: Set<String>.unmodifiable(burstCounts.keys),
      bursts: List<DanmakuBurstItem>.unmodifiable(burstItems),
      buckets: List<DanmakuDensityBucket>.unmodifiable(buckets),
      peaks: List<DanmakuBurstPeak>.unmodifiable(
        DanmakuBurstPeakExtractor.extractPeaks(buckets: buckets, bursts: burstItems),
      ),
      highlights: detectHighlightPeaks(buckets: buckets, bursts: burstItems),
    );
  }

  bool _isModeAllowed(DanmakuMode mode) {
    return switch (mode) {
      DanmakuMode.topFixed => _filterConfig.showTop,
      DanmakuMode.bottomFixed => _filterConfig.showBottom,
      DanmakuMode.advanced => _filterConfig.showAdvanced,
      DanmakuMode.scrollRtl || DanmakuMode.reverseScrollLtr => _filterConfig.showScroll,
    };
  }

  void _updateSourceAlignment() {
    // Self-sent comments are already on the media clock.
    DanmakuSourceBucket? reference;
    if (_filterConfig.autoAlignEnabled) {
      for (final bucket in _sources.values) {
        if (!bucket.info.enabled ||
            bucket.info.sourceId == 'user_local' ||
            bucket.info.sourceId == pipelineSupplementalSourceId) {
          continue;
        }
        if (reference == null || bucket.rawComments.length > reference.rawComments.length) {
          reference = bucket;
        }
      }
    }
    final results = <String, DanmakuAlignmentResult>{};
    for (final bucket in _sources.values) {
      final sourceId = bucket.info.sourceId;
      if (sourceId == pipelineSupplementalSourceId) continue;
      final manual = bucket.manualOffsetMs;
      final canAlign =
          reference != null &&
          !identical(reference, bucket) &&
          bucket.info.enabled &&
          sourceId != 'user_local';
      final result = canAlign
          ? _align(reference, bucket)
          : DanmakuAlignmentResult(
              sourceId: sourceId,
              suggestedOffsetMs: 0,
              appliedOffsetMs: manual ?? 0,
              confidence: 0,
              autoApplied: false,
              manualOverride: manual != null,
              reason: identical(reference, bucket) ? 'reference' : null,
            );
      results[sourceId] = result;
      bucket.setInfo(offset: Duration(milliseconds: result.appliedOffsetMs));
    }
    final supplement = _sources[pipelineSupplementalSourceId];
    final primary = _sources['danmu_api'];
    if (supplement != null && primary != null) {
      // Keep the primary on its existing clock even if the supplement is
      // larger. Evaluate compatibility independently of manual overrides.
      final alignment = _relativeAlignment(primary, supplement);
      final compatible =
          alignment.autoApplied &&
          (_filterConfig.autoAlignEnabled || alignment.suggestedOffsetMs == 0);
      final enabled = supplement.manualEnabled ?? (primary.info.enabled && compatible);
      final manual = supplement.manualOffsetMs;
      final auto = enabled && compatible && manual == null;
      final offset =
          manual ?? (auto ? primary.info.offset.inMilliseconds + alignment.appliedOffsetMs : 0);
      supplement.setInfo(
        enabled: enabled,
        offset: Duration(milliseconds: offset),
      );
      results[pipelineSupplementalSourceId] = alignment.copyWith(
        appliedOffsetMs: offset,
        autoApplied: auto,
        manualOverride: manual != null,
      );
    }
    _alignmentResults = Map.unmodifiable(results);
  }

  DanmakuAlignmentResult _align(DanmakuSourceBucket reference, DanmakuSourceBucket target) {
    // The reference may occur later in source order. Its old published
    // offset may itself be a previous automatic adjustment.
    final relative = _relativeAlignment(reference, target);
    final referenceMs = reference.manualOffsetMs ?? 0;
    final manual = target.manualOffsetMs;
    return relative.copyWith(
      appliedOffsetMs:
          manual ?? (relative.autoApplied ? referenceMs + relative.appliedOffsetMs : 0),
      manualOverride: manual != null,
      autoApplied: manual == null && relative.autoApplied,
      reason: manual == null ? relative.reason : 'manualOverride',
    );
  }

  DanmakuAlignmentResult _relativeAlignment(
    DanmakuSourceBucket reference,
    DanmakuSourceBucket target,
  ) {
    final (left, right) = _anchorInputs(reference, target);
    final estimate = DanmakuOffsetEstimator.estimate(reference: left, target: right);
    final relativeMs = (estimate.offsetSeconds * 1000).round();
    return DanmakuAlignmentResult(
      sourceId: target.info.sourceId,
      suggestedOffsetMs: relativeMs,
      appliedOffsetMs: estimate.accepted ? relativeMs : 0,
      confidence: estimate.confidence,
      autoApplied: estimate.accepted,
      manualOverride: false,
      reason: estimate.reason,
    );
  }

  // Some exports prepend the source label to every line. Only ignore it for
  // exact copies, with the same ordered payloads and the same timestamp delta
  // on every row. Keep raw clocks, displayed text and all estimator vetoes.
  static (List<DanmakuComment>, List<DanmakuComment>) _anchorInputs(
    DanmakuSourceBucket reference,
    DanmakuSourceBucket target,
  ) {
    final a = reference.rawComments;
    final b = target.rawComments;
    final left = reference.info.label;
    final right = target.info.label;
    if (a.isEmpty || a.length != b.length || left.isEmpty || right.isEmpty || left == right) {
      return (a, b);
    }
    final shift = a.first.timestamp - b.first.timestamp;
    for (var i = 0; i < a.length; i++) {
      if (!a[i].text.startsWith('$left ') ||
          !b[i].text.startsWith('$right ') ||
          a[i].timestamp - b[i].timestamp != shift ||
          a[i].text.substring(left.length) != b[i].text.substring(right.length)) {
        return (a, b);
      }
    }
    List<DanmakuComment> untag(List<DanmakuComment> rows, String label) => [
      for (final c in rows)
        DanmakuComment(
          id: c.id,
          sourceId: c.sourceId,
          timestamp: c.timestamp,
          text: c.text.substring(label.length + 1),
          mode: c.mode,
          colorArgb: c.colorArgb,
          fontSize: c.fontSize,
          isSelf: c.isSelf,
        ),
    ];
    return (untag(a, left), untag(b, right));
  }

  List<DanmakuComment> _clusterBursts(
    List<DanmakuComment> comments,
    Map<String, int> counts,
    List<DanmakuBurstItem> burstItems,
  ) {
    final out = <DanmakuComment>[];
    final byMode = <DanmakuMode, List<DanmakuBurstSourceEntry>>{};
    for (var i = 0; i < comments.length; i++) {
      final comment = comments[i];
      if (comment.isSelf) {
        out.add(comment);
      } else {
        (byMode[comment.mode] ??= []).add(
          DanmakuBurstSourceEntry(
            id: '$i',
            text: DanmakuTextConverter.convert(comment.text, DanmakuScriptMode.toSimplified),
            timestampMs: comment.timestamp.inMilliseconds,
          ),
        );
      }
    }
    for (final items in byMode.values) {
      for (final burst in DanmakuBurstClusterer.cluster(items: items)) {
        final representative = comments[int.parse(burst.sourceItemIds.first)];
        if (burst.repeatCount == 1) {
          out.add(representative);
          continue;
        }
        final label =
            representative.text + burst.displayText.substring(burst.displayText.lastIndexOf(' ×'));
        burstItems.add(burst.copyWith(displayText: label));
        counts[representative.id] = burst.repeatCount;
        out.add(
          DanmakuComment(
            id: representative.id,
            sourceId: representative.sourceId,
            timestamp: representative.timestamp,
            text: label,
            mode: representative.mode,
            colorArgb: representative.colorArgb,
            fontSize: representative.fontSize,
          ),
        );
      }
    }
    return out;
  }
}
