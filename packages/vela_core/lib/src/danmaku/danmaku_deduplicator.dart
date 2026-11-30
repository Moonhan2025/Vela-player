import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'danmaku_pipeline.dart';

/// Tuning parameters for a given [DanmakuDedupStrength].
@immutable
class DanmakuDedupOptions {
  const DanmakuDedupOptions({
    required this.exactWindow,
    required this.nearWindow,
    required this.crossSourceWindow,
    required this.nearSimilarityThreshold,
    required this.crossSourceSimilarityThreshold,
    required this.minFuzzyLength,
    required this.minLengthRatio,
  });

  factory DanmakuDedupOptions.forStrength(DanmakuDedupStrength strength) {
    return switch (strength) {
      DanmakuDedupStrength.off => const DanmakuDedupOptions(
          exactWindow: Duration.zero,
          nearWindow: Duration.zero,
          crossSourceWindow: Duration.zero,
          nearSimilarityThreshold: 1.0,
          crossSourceSimilarityThreshold: 1.0,
          minFuzzyLength: 999,
          minLengthRatio: 1.0,
        ),
      DanmakuDedupStrength.standard => const DanmakuDedupOptions(
          exactWindow: Duration(milliseconds: 1500),
          nearWindow: Duration(milliseconds: 2200),
          crossSourceWindow: Duration(milliseconds: 3200),
          nearSimilarityThreshold: 0.84,
          crossSourceSimilarityThreshold: 0.85,
          minFuzzyLength: 4,
          minLengthRatio: 0.72,
        ),
      DanmakuDedupStrength.aggressive => const DanmakuDedupOptions(
          exactWindow: Duration(milliseconds: 2500),
          nearWindow: Duration(milliseconds: 3500),
          crossSourceWindow: Duration(milliseconds: 4500),
          nearSimilarityThreshold: 0.76,
          crossSourceSimilarityThreshold: 0.78,
          minFuzzyLength: 4,
          minLengthRatio: 0.65,
        ),
    };
  }

  final Duration exactWindow;
  final Duration nearWindow;
  final Duration crossSourceWindow;
  final double nearSimilarityThreshold;
  final double crossSourceSimilarityThreshold;
  final int minFuzzyLength;
  final double minLengthRatio;

  Duration get maxWindow {
    var m = exactWindow;
    if (nearWindow > m) m = nearWindow;
    if (crossSourceWindow > m) m = crossSourceWindow;
    return m;
  }
}

/// Telemetry emitted by [DanmakuDeduplicator.deduplicate] for objective
/// acceptance checks (latency, retention rate, layer breakdown).
@immutable
class DanmakuDedupStats {
  const DanmakuDedupStats({
    required this.inputCount,
    required this.outputCount,
    required this.exactMergedCount,
    required this.nearMergedCount,
    required this.crossSourceMergedCount,
    required this.selfPreservedCount,
    required this.elapsedMicroseconds,
  });

  final int inputCount;
  final int outputCount;
  final int exactMergedCount;
  final int nearMergedCount;
  final int crossSourceMergedCount;
  final int selfPreservedCount;
  final int elapsedMicroseconds;

  int get totalMergedCount =>
      exactMergedCount + nearMergedCount + crossSourceMergedCount;

  double get retentionRate =>
      inputCount == 0 ? 1.0 : outputCount / inputCount;
}

/// Output of [DanmakuDeduplicator.deduplicate].
@immutable
class DanmakuDedupResult {
  const DanmakuDedupResult({
    required this.comments,
    required this.mergeCountsById,
    required this.stats,
  });

  final List<DanmakuComment> comments;

  /// Only contains representative IDs with `count > 1`.
  final Map<String, int> mergeCountsById;
  final DanmakuDedupStats stats;
}

class _DedupCluster {
  _DedupCluster({
    required this.rep,
    required this.nearKey,
    required this.numericSignature,
    required this.bigrams,
  }) : sourceIds = <String>{rep.sourceId};

  final DanmakuComment rep;
  final String nearKey;
  final String numericSignature;
  final Map<String, int> bigrams;
  final Set<String> sourceIds;
  int count = 1;
  int lastVisited = 0;
}

/// Three-layer pure-Dart danmaku deduplication engine:
/// 1. Exact match (same mode + trimmed/case-folded text within exact window).
/// 2. Near match (fullwidth/punctuation/elongation normalization + guarded
///    bigram Dice similarity within near window).
/// 3. Cross-source merge (absorbs timeline jitter between local sidecar and
///    remote sources over a wider window while preserving [DanmakuComment.isSelf]).
abstract final class DanmakuDeduplicator {
  static final RegExp _multiSpaceRegex = RegExp(r'\s+');
  static final RegExp _nonWordUnicodeRegex = RegExp(
    r'[^\p{L}\p{N}]+',
    unicode: true,
  );
  static final RegExp _digitsRegex = RegExp(r'\d+');
  static final RegExp _slang233Regex = RegExp(r'23{3,}');
  static final RegExp _slang666Regex = RegExp(r'6{4,}');

  static DanmakuDedupResult deduplicate(
    List<DanmakuComment> comments, {
    DanmakuDedupStrength strength = DanmakuDedupStrength.standard,
    DanmakuDedupOptions? optionsOverride,
  }) {
    final watch = Stopwatch()..start();
    if (comments.isEmpty) {
      watch.stop();
      return DanmakuDedupResult(
        comments: const <DanmakuComment>[],
        mergeCountsById: const <String, int>{},
        stats: DanmakuDedupStats(
          inputCount: 0,
          outputCount: 0,
          exactMergedCount: 0,
          nearMergedCount: 0,
          crossSourceMergedCount: 0,
          selfPreservedCount: 0,
          elapsedMicroseconds: watch.elapsedMicroseconds,
        ),
      );
    }

    final sorted = _ensureSorted(comments);
    if (strength == DanmakuDedupStrength.off) {
      var selfCount = 0;
      for (final c in sorted) {
        if (c.isSelf) selfCount++;
      }
      watch.stop();
      return DanmakuDedupResult(
        comments: sorted,
        mergeCountsById: const <String, int>{},
        stats: DanmakuDedupStats(
          inputCount: sorted.length,
          outputCount: sorted.length,
          exactMergedCount: 0,
          nearMergedCount: 0,
          crossSourceMergedCount: 0,
          selfPreservedCount: selfCount,
          elapsedMicroseconds: watch.elapsedMicroseconds,
        ),
      );
    }

    final options = optionsOverride ?? DanmakuDedupOptions.forStrength(strength);
    final maxWindow = options.maxWindow;

    final exactClusters = <String, _DedupCluster>{};
    final nearClusters = <String, _DedupCluster>{};
    final fuzzyIndex = <DanmakuMode, Map<String, List<_DedupCluster>>>{};

    final output = <DanmakuComment>[];
    final countsById = <String, int>{};

    var exactMerged = 0;
    var nearMerged = 0;
    var crossSourceMerged = 0;
    var selfPreserved = 0;
    var visitStamp = 0;

    for (final c in sorted) {
      // Hard invariant: user's own comments are never merged away and never
      // absorb external comments.
      if (c.isSelf) {
        output.add(c);
        selfPreserved++;
        continue;
      }

      final exactKey = normalizeExact(c.text);
      final exactBucketKey = '${c.mode.index}:$exactKey';

      // Layer 1: Exact match within exactWindow (or Layer 3 if different source).
      final exactHit = exactClusters[exactBucketKey];
      if (exactHit != null) {
        final delta = c.timestamp - exactHit.rep.timestamp;
        final isCrossSource = !exactHit.sourceIds.contains(c.sourceId);
        final limit =
            isCrossSource ? options.crossSourceWindow : options.exactWindow;
        if (delta <= limit) {
          _absorb(exactHit, c, countsById);
          if (isCrossSource) {
            crossSourceMerged++;
          } else {
            exactMerged++;
          }
          continue;
        }
      }

      final nearKey = normalizeNear(c.text);
      final nearBucketKey = '${c.mode.index}:$nearKey';

      // Layer 2a / Layer 3a: Normalized near-exact match (O(1)).
      if (nearKey.isNotEmpty) {
        final nearHit = nearClusters[nearBucketKey];
        if (nearHit != null) {
          final delta = c.timestamp - nearHit.rep.timestamp;
          final isCrossSource = !nearHit.sourceIds.contains(c.sourceId);
          final limit =
              isCrossSource ? options.crossSourceWindow : options.nearWindow;
          if (delta <= limit) {
            _absorb(nearHit, c, countsById);
            if (isCrossSource) {
              crossSourceMerged++;
            } else {
              nearMerged++;
            }
            continue;
          }
        }
      }

      // Layer 2b / Layer 3b: Guarded bigram Dice similarity for longer strings.
      final numericSig = _extractNumericSignature(nearKey);
      Map<String, int>? bigrams;
      if (nearKey.length >= options.minFuzzyLength) {
        bigrams = _extractBigrams(nearKey);
        final modeIndex = fuzzyIndex[c.mode];
        if (modeIndex != null && bigrams.isNotEmpty) {
          visitStamp++;
          _DedupCluster? bestCandidate;
          var bestScore = 0.0;
          var bestCrossSource = false;

          final probeKeys = _selectIndexKeys(bigrams);
          for (final bg in probeKeys) {
            final bucket = modeIndex[bg];
            if (bucket == null || bucket.isEmpty) continue;
            var expired = 0;
            while (expired < bucket.length &&
                c.timestamp - bucket[expired].rep.timestamp > maxWindow) {
              expired++;
            }
            if (expired > 0) {
              bucket.removeRange(0, expired);
            }
            for (final candidate in bucket) {
              if (candidate.lastVisited == visitStamp) continue;
              candidate.lastVisited = visitStamp;

              final isCrossSource = !candidate.sourceIds.contains(c.sourceId);
              final limit = isCrossSource
                  ? options.crossSourceWindow
                  : options.nearWindow;
              if (c.timestamp - candidate.rep.timestamp > limit) continue;

              // Never merge two comments carrying different numbers (e.g.
              // "第1集" vs "第2集" or "10分" vs "9分").
              if (candidate.numericSignature != numericSig) continue;

              final minLen = math.min(nearKey.length, candidate.nearKey.length);
              final maxLen = math.max(nearKey.length, candidate.nearKey.length);
              if (maxLen == 0 || (minLen / maxLen) < options.minLengthRatio) {
                continue;
              }

              final score = _bigramDice(
                bigrams,
                nearKey.length - 1,
                candidate.bigrams,
                candidate.nearKey.length - 1,
              );
              final threshold = isCrossSource
                  ? options.crossSourceSimilarityThreshold
                  : options.nearSimilarityThreshold;
              if (score >= threshold && score > bestScore) {
                bestScore = score;
                bestCandidate = candidate;
                bestCrossSource = isCrossSource;
              }
            }
          }

          if (bestCandidate != null) {
            _absorb(bestCandidate, c, countsById);
            if (bestCrossSource) {
              crossSourceMerged++;
            } else {
              nearMerged++;
            }
            continue;
          }
        }
      }

      // No match across all 3 layers: open a new representative cluster.
      final cluster = _DedupCluster(
        rep: c,
        nearKey: nearKey,
        numericSignature: numericSig,
        bigrams: bigrams ?? const <String, int>{},
      );
      output.add(c);
      exactClusters[exactBucketKey] = cluster;
      if (nearKey.isNotEmpty) {
        nearClusters[nearBucketKey] = cluster;
      }
      if (bigrams != null && bigrams.isNotEmpty) {
        final modeIndex = fuzzyIndex.putIfAbsent(
          c.mode,
          () => <String, List<_DedupCluster>>{},
        );
        for (final bg in _selectIndexKeys(bigrams)) {
          modeIndex.putIfAbsent(bg, () => <_DedupCluster>[]).add(cluster);
        }
      }
    }

    watch.stop();
    return DanmakuDedupResult(
      comments: output,
      mergeCountsById: countsById,
      stats: DanmakuDedupStats(
        inputCount: sorted.length,
        outputCount: output.length,
        exactMergedCount: exactMerged,
        nearMergedCount: nearMerged,
        crossSourceMergedCount: crossSourceMerged,
        selfPreservedCount: selfPreserved,
        elapsedMicroseconds: watch.elapsedMicroseconds,
      ),
    );
  }

  /// Layer 1 canonicalization: trim, collapse spaces, lowercase ASCII.
  static String normalizeExact(String raw) {
    return raw.trim().replaceAll(_multiSpaceRegex, ' ').toLowerCase();
  }

  /// Layer 2/3 canonicalization: fullwidth->halfwidth, strip punctuation &
  /// symbols, normalize anime slang (`2333+` -> `233`, `6666+` -> `666`), and
  /// collapse 3+ repeated non-digit characters to 2 (`哈哈哈哈哈` -> `哈哈`).
  static String normalizeNear(String raw) {
    final halfWidth = _toHalfWidth(raw).toLowerCase();
    final stripped = halfWidth.replaceAll(_nonWordUnicodeRegex, '');
    if (stripped.isEmpty) return '';

    final slang = stripped
        .replaceAll(_slang233Regex, '233')
        .replaceAll(_slang666Regex, '666');

    final out = StringBuffer();
    int? prevRune;
    var runLen = 0;
    for (final rune in slang.runes) {
      final isAsciiDigit = rune >= 0x30 && rune <= 0x39;
      if (!isAsciiDigit && rune == prevRune) {
        runLen++;
        if (runLen <= 2) {
          out.writeCharCode(rune);
        }
      } else {
        prevRune = rune;
        runLen = 1;
        out.writeCharCode(rune);
      }
    }
    return out.toString();
  }

  static void _absorb(
    _DedupCluster cluster,
    DanmakuComment incoming,
    Map<String, int> countsById,
  ) {
    cluster.count++;
    cluster.sourceIds.add(incoming.sourceId);
    countsById[cluster.rep.id] = cluster.count;
  }

  static List<DanmakuComment> _ensureSorted(List<DanmakuComment> comments) {
    var alreadySorted = true;
    for (var i = 1; i < comments.length; i++) {
      if (comments[i].timestamp < comments[i - 1].timestamp) {
        alreadySorted = false;
        break;
      }
    }
    if (alreadySorted) return List<DanmakuComment>.of(comments);
    return List<DanmakuComment>.of(comments)
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  static String _toHalfWidth(String input) {
    final buf = StringBuffer();
    for (final code in input.codeUnits) {
      if (code == 0x3000) {
        buf.writeCharCode(0x20);
      } else if (code >= 0xFF01 && code <= 0xFF5E) {
        buf.writeCharCode(code - 0xFEE0);
      } else {
        buf.writeCharCode(code);
      }
    }
    return buf.toString();
  }

  static String _extractNumericSignature(String normalized) {
    final matches = _digitsRegex.allMatches(normalized);
    if (matches.isEmpty) return '';
    return matches.map((m) => m.group(0)!).join(',');
  }

  static Map<String, int> _extractBigrams(String s) {
    final map = <String, int>{};
    for (var i = 0; i < s.length - 1; i++) {
      final bg = s.substring(i, i + 2);
      map[bg] = (map[bg] ?? 0) + 1;
    }
    return map;
  }

  static Iterable<String> _selectIndexKeys(Map<String, int> bigrams) {
    if (bigrams.length <= 8) return bigrams.keys;
    return bigrams.keys.take(8);
  }

  static double _bigramDice(
    Map<String, int> a,
    int totalA,
    Map<String, int> b,
    int totalB,
  ) {
    final denom = totalA + totalB;
    if (denom <= 0) return 0.0;
    final smaller = a.length <= b.length ? a : b;
    final larger = a.length <= b.length ? b : a;
    var intersection = 0;
    for (final entry in smaller.entries) {
      final other = larger[entry.key];
      if (other != null) {
        intersection += math.min(entry.value, other);
      }
    }
    return (2.0 * intersection) / denom;
  }
}

