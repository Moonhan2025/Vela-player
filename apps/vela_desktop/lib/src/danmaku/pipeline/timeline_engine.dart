import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku_parser.dart';
import 'pipeline_models.dart';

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
  Duration _mediaDuration = Duration.zero;
  int _heatmapSegments = 120;
  int _timelineRevision = 0;
  final _timelineChanges = ValueNotifier<int>(0);
  int _seekRevision = 0;
  double _playbackRate = 1;
  int _debugTimelineRebuildCount = 0;
  int _buildRevision = 0;

  List<DanmakuDensityBucket> get currentDensityBuckets => _densityBuckets;

  List<DanmakuBurstPeak> get currentBurstPeaks => _burstPeaks;

  DanmakuFilterConfig get filterConfig => _filterConfig;

  int get timelineRevision => _timelineRevision;
  Listenable get timelineChanges => _timelineChanges;

  Map<String, DanmakuAlignmentResult> get alignmentResults => _alignmentResults;
  int get seekRevision => _seekRevision;
  double get playbackRate => _playbackRate;

  List<DanmakuComment> get mergedComments => _mergedComments;

  int mergeCountFor(String commentId) => _mergeCountsById[commentId] ?? 1;
  bool hasFormattedBurst(String commentId) => _formattedBurstIds.contains(commentId);

  void markPlaybackSeek() => _seekRevision++;

  void setPlaybackRate(double rate) {
    if (rate.isFinite && rate > 0) _playbackRate = rate;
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
    if (_mergedComments.isEmpty) return const <DanmakuComment>[];

    final minTime = position - lookbehind;
    final maxTime = position + lookahead;

    final startIdx = _lowerBound(_mergedComments, minTime);
    final endIdx = _upperBound(_mergedComments, maxTime);
    if (startIdx >= endIdx) return const <DanmakuComment>[];
    return _mergedComments.sublist(startIdx, endIdx);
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
    if (!disposed) _timelineChanges.value = _timelineRevision;
  }
}

extension TimelinePublication on TimelineEngine {
  Duration get mediaDuration => _mediaDuration;
  set mediaDuration(Duration value) => _mediaDuration = value;
  set heatmapSegments(int value) => _heatmapSegments = value;
  set activeFilter(DanmakuFilterConfig config) => _filterConfig = config;
  void bumpTimelineRevision() => _bumpTimelineRevision();
  void disposeTimeline() => _timelineChanges.dispose();

  void clearPublishedTimeline() {
    _mergedComments = const <DanmakuComment>[];
    _mergeCountsById = const <String, int>{};
    _formattedBurstIds = const {};
    _alignmentResults = const {};
    _densityBuckets = const <DanmakuDensityBucket>[];
    _burstItems = const [];
    _burstPeaks = const [];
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
      comments: List<DanmakuComment>.unmodifiable(deduped.comments.map(displayed)),
      infos: List<DanmakuSourceInfo>.unmodifiable(_sources.values.map((e) => e.info)),
      alignment: _alignmentResults,
      counts: Map<String, int>.unmodifiable({...deduped.mergeCountsById, ...burstCounts}),
      formatted: Set<String>.unmodifiable(burstCounts.keys),
      bursts: List<DanmakuBurstItem>.unmodifiable(burstItems),
      buckets: List<DanmakuDensityBucket>.unmodifiable(buckets),
      peaks: List<DanmakuBurstPeak>.unmodifiable(
        DanmakuBurstPeakExtractor.extractPeaks(buckets: buckets, bursts: burstItems),
      ),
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
    List<int>? referenceTimes;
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
          ? DanmakuCrossSourceAligner.align(
              sourceId: sourceId,
              referenceTimestampsMs: referenceTimes ??= [
                for (final comment in reference.rawComments) comment.timestamp.inMilliseconds,
              ],
              targetTimestampsMs: [
                for (final comment in bucket.rawComments) comment.timestamp.inMilliseconds,
              ],
              manualOffsetMs: manual,
            )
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
      final alignment = DanmakuCrossSourceAligner.align(
        sourceId: pipelineSupplementalSourceId,
        referenceTimestampsMs: [for (final c in primary.rawComments) c.timestamp.inMilliseconds],
        targetTimestampsMs: [for (final c in supplement.rawComments) c.timestamp.inMilliseconds],
      );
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
