import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../text/text_similarity.dart';
import 'danmaku_pipeline.dart';
import 'danmaku_text_converter.dart';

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
    required this.totalBigrams,
  }) : sourceIds = <String>{rep.sourceId};

  final DanmakuComment rep;
  final String nearKey;
  final String numericSignature;
  final Map<int, int> bigrams;
  final int totalBigrams;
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

    if (strength == DanmakuDedupStrength.off) {
      final sorted = _ensureSorted(comments, copyIfSorted: true);
      var selfCount = 0;
      for (var i = 0; i < sorted.length; i++) {
        if (sorted[i].isSelf) selfCount++;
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

    final sorted = _ensureSorted(comments, copyIfSorted: false);
    final options = optionsOverride ?? DanmakuDedupOptions.forStrength(strength);
    final maxWindow = options.maxWindow;
    final exactWindow = options.exactWindow;
    final nearWindow = options.nearWindow;
    final crossSourceWindow = options.crossSourceWindow;
    final minFuzzyLength = options.minFuzzyLength;
    final minLengthRatio = options.minLengthRatio;
    final nearThreshold = options.nearSimilarityThreshold;
    final crossThreshold = options.crossSourceSimilarityThreshold;

    final modeCount = DanmakuMode.values.length;
    final exactByMode = List<Map<String, _DedupCluster>?>.filled(
      modeCount,
      null,
    );
    final nearByMode = List<Map<String, _DedupCluster>?>.filled(
      modeCount,
      null,
    );
    final fuzzyByMode = List<Map<int, Queue<_DedupCluster>>?>.filled(
      modeCount,
      null,
    );

    final output = <DanmakuComment>[];
    final countsById = <String, int>{};

    var exactMerged = 0;
    var nearMerged = 0;
    var crossSourceMerged = 0;
    var selfPreserved = 0;
    var visitStamp = 0;
    final active = Queue<(String, _DedupCluster)>();

    for (var i = 0; i < sorted.length; i++) {
      final c = sorted[i];
      // Hard invariant: user's own comments are never merged away and never
      // absorb external comments.
      if (c.isSelf) {
        output.add(c);
        selfPreserved++;
        continue;
      }

      while (active.isNotEmpty &&
          c.timestamp - active.first.$2.rep.timestamp > maxWindow) {
        final (key, old) = active.removeFirst();
        final mode = old.rep.mode.index;
        final exact = exactByMode[mode];
        final near = nearByMode[mode];
        if (identical(exact?[key], old)) exact!.remove(key);
        if (identical(near?[old.nearKey], old)) near!.remove(old.nearKey);
        final index = fuzzyByMode[mode];
        for (final bg in old.bigrams.keys.take(8)) {
          final queue = index![bg]!;
          queue.removeFirst();
          if (queue.isEmpty) index.remove(bg);
        }
      }
      final comparison = DanmakuTextConverter.convert(
        c.text,
        DanmakuScriptMode.toSimplified,
      );
      final modeIdx = c.mode.index;
      final exactClusters = exactByMode[modeIdx] ??= <String, _DedupCluster>{};
      final exactKey = normalizeExact(comparison);

      // Layer 1: Exact match within exactWindow (or Layer 3 if different source).
      final exactHit = exactClusters[exactKey];
      if (exactHit != null) {
        final delta = c.timestamp - exactHit.rep.timestamp;
        final isCrossSource = !exactHit.sourceIds.contains(c.sourceId);
        final limit = isCrossSource ? crossSourceWindow : exactWindow;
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

      final nearKey = normalizeNear(comparison);

      // Layer 2a / Layer 3a: Normalized near-exact match (O(1)).
      Map<String, _DedupCluster>? nearClusters;
      if (nearKey.isNotEmpty) {
        nearClusters = nearByMode[modeIdx] ??= <String, _DedupCluster>{};
        final nearHit = nearClusters[nearKey];
        if (nearHit != null) {
          final delta = c.timestamp - nearHit.rep.timestamp;
          final isCrossSource = !nearHit.sourceIds.contains(c.sourceId);
          final limit = isCrossSource ? crossSourceWindow : nearWindow;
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
      Map<int, int>? bigrams;
      final nearLen = nearKey.length;
      if (nearLen >= minFuzzyLength) {
        bigrams = _intBigrams(nearKey);
        final modeIndex = fuzzyByMode[modeIdx];
        if (modeIndex != null && bigrams.isNotEmpty) {
          visitStamp++;
          _DedupCluster? bestCandidate;
          var bestScore = 0.0;
          var bestCrossSource = false;
          final totalA = nearLen - 1;

          var probed = 0;
          for (final bg in bigrams.keys) {
            if (probed++ >= 8) break;
            final bucket = modeIndex[bg];
            if (bucket == null || bucket.isEmpty) continue;
            for (final candidate in bucket) {
              if (candidate.lastVisited == visitStamp) continue;
              candidate.lastVisited = visitStamp;

              final isCrossSource = !candidate.sourceIds.contains(c.sourceId);
              final limit = isCrossSource ? crossSourceWindow : nearWindow;
              if (c.timestamp - candidate.rep.timestamp > limit) continue;

              // Never merge two comments carrying different numbers (e.g.
              // "第1集" vs "第2集" or "10分" vs "9分").
              if (candidate.numericSignature != numericSig) continue;

              final cLen = candidate.nearKey.length;
              final minLen = nearLen < cLen ? nearLen : cLen;
              final maxLen = nearLen > cLen ? nearLen : cLen;
              if (maxLen == 0 || (minLen / maxLen) < minLengthRatio) {
                continue;
              }

              final score = _intBigramDice(
                bigrams,
                totalA,
                candidate.bigrams,
                candidate.totalBigrams,
              );
              final threshold =
                  isCrossSource ? crossThreshold : nearThreshold;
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
        bigrams: bigrams ?? const <int, int>{},
        totalBigrams: nearLen > 1 ? nearLen - 1 : 0,
      );
      output.add(c);
      active.add((exactKey, cluster));
      exactClusters[exactKey] = cluster;
      if (nearClusters != null) {
        nearClusters[nearKey] = cluster;
      }
      if (bigrams != null && bigrams.isNotEmpty) {
        final modeIndex = fuzzyByMode[modeIdx] ??=
            <int, Queue<_DedupCluster>>{};
        var inserted = 0;
        for (final bg in bigrams.keys) {
          if (inserted++ >= 8) break;
          modeIndex.putIfAbsent(bg, () => Queue<_DedupCluster>()).add(cluster);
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
    final len = raw.length;
    if (len == 0) return '';

    var start = 0;
    var end = len;
    while (start < end) {
      final c = raw.codeUnitAt(start);
      if (c == 0x20 || (c >= 0x09 && c <= 0x0D)) {
        start++;
      } else if (c >= 0x80) {
        return raw.trim().replaceAll(_multiSpaceRegex, ' ').toLowerCase();
      } else {
        break;
      }
    }
    while (end > start) {
      final c = raw.codeUnitAt(end - 1);
      if (c == 0x20 || (c >= 0x09 && c <= 0x0D)) {
        end--;
      } else if (c >= 0x80) {
        return raw.trim().replaceAll(_multiSpaceRegex, ' ').toLowerCase();
      } else {
        break;
      }
    }
    if (start == end) return '';

    var needsEdit = false;
    var prevSpace = false;
    for (var i = start; i < end; i++) {
      final c = raw.codeUnitAt(i);
      if (c == 0x20) {
        if (prevSpace) {
          needsEdit = true;
          break;
        }
        prevSpace = true;
      } else if (c >= 0x09 && c <= 0x0D) {
        needsEdit = true;
        break;
      } else if (c >= 0x41 && c <= 0x5A) {
        needsEdit = true;
        break;
      } else if (c >= 0x80 && !_isKnownCaselessNonAscii(c)) {
        return raw.trim().replaceAll(_multiSpaceRegex, ' ').toLowerCase();
      } else {
        prevSpace = false;
      }
    }

    if (!needsEdit) {
      return (start == 0 && end == len) ? raw : raw.substring(start, end);
    }

    final out = StringBuffer();
    prevSpace = false;
    for (var i = start; i < end; i++) {
      var c = raw.codeUnitAt(i);
      if (c == 0x20 || (c >= 0x09 && c <= 0x0D)) {
        if (!prevSpace) {
          out.writeCharCode(0x20);
          prevSpace = true;
        }
        continue;
      }
      prevSpace = false;
      if (c >= 0x41 && c <= 0x5A) {
        c += 32;
      } else if (c >= 0x80 && !_isKnownCaselessNonAscii(c)) {
        return raw.trim().replaceAll(_multiSpaceRegex, ' ').toLowerCase();
      }
      out.writeCharCode(c);
    }
    return out.toString();
  }

  /// Layer 2/3 canonicalization: fullwidth->halfwidth, strip punctuation &
  /// symbols, normalize anime slang (`2333+` -> `233`, `6666+` -> `666`), and
  /// collapse 3+ repeated non-digit characters to 2 (`哈哈哈哈哈` -> `哈哈`).
  static String normalizeNear(String raw) {
    final len = raw.length;
    if (len == 0) return '';

    final out = StringBuffer();
    var prevOutChar = -1;
    var nonDigitRun = 0;
    var in23Run = false;
    var threeCount = 0;
    var sixCount = 0;

    for (var i = 0; i < len; i++) {
      var c = raw.codeUnitAt(i);
      if (c == 0x3000) {
        continue;
      }
      if (c >= 0xFF01 && c <= 0xFF5E) {
        c -= 0xFEE0;
      }

      if (c < 0x80) {
        if (c >= 0x41 && c <= 0x5A) {
          c += 32;
        } else if (!((c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39))) {
          continue;
        }
      } else if (!_isKeptNonAsciiWord(c)) {
        if (_isSkippedNonAsciiPunct(c)) {
          continue;
        }
        return _normalizeNearSlow(raw);
      }

      if (c >= 0x30 && c <= 0x39) {
        prevOutChar = -1;
        nonDigitRun = 0;
        if (c == 0x32) {
          in23Run = true;
          threeCount = 0;
          sixCount = 0;
          out.writeCharCode(c);
        } else if (c == 0x33) {
          sixCount = 0;
          if (in23Run) {
            if (threeCount < 2) {
              threeCount++;
              out.writeCharCode(c);
            }
          } else {
            out.writeCharCode(c);
          }
        } else if (c == 0x36) {
          in23Run = false;
          threeCount = 0;
          if (sixCount < 3) {
            sixCount++;
            out.writeCharCode(c);
          }
        } else {
          in23Run = false;
          threeCount = 0;
          sixCount = 0;
          out.writeCharCode(c);
        }
      } else {
        in23Run = false;
        threeCount = 0;
        sixCount = 0;
        if (c == prevOutChar) {
          nonDigitRun++;
          if (nonDigitRun <= 2) {
            out.writeCharCode(c);
          }
        } else {
          prevOutChar = c;
          nonDigitRun = 1;
          out.writeCharCode(c);
        }
      }
    }

    return out.toString();
  }

  static String _normalizeNearSlow(String raw) {
    final halfWidth = toHalfWidth(raw).toLowerCase();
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

  static bool _isKnownCaselessNonAscii(int c) {
    return (c >= 0x4E00 && c <= 0x9FFF) ||
        (c >= 0x3001 && c <= 0x30FF) ||
        (c >= 0x3400 && c <= 0x4DBF) ||
        (c >= 0xAC00 && c <= 0xD7AF) ||
        (c >= 0xF900 && c <= 0xFAFF) ||
        (c >= 0xFF01 && c <= 0xFF5E) ||
        c == 0x2018 ||
        c == 0x2019 ||
        c == 0x201C ||
        c == 0x201D;
  }

  static bool _isKeptNonAsciiWord(int c) {
    return (c >= 0x4E00 && c <= 0x9FFF) ||
        (c >= 0x3041 && c <= 0x3096) ||
        (c >= 0x30A1 && c <= 0x30FA) ||
        c == 0x30FC ||
        (c >= 0xAC00 && c <= 0xD7AF) ||
        (c >= 0x3400 && c <= 0x4DBF) ||
        (c >= 0xF900 && c <= 0xFAFF) ||
        (c >= 0x3005 && c <= 0x3007);
  }

  static bool _isSkippedNonAsciiPunct(int c) {
    return c == 0x3001 ||
        c == 0x3002 ||
        (c >= 0x3008 && c <= 0x301F) ||
        c == 0x30FB ||
        c == 0x2018 ||
        c == 0x2019 ||
        c == 0x201C ||
        c == 0x201D ||
        c == 0x2013 ||
        c == 0x2014 ||
        c == 0x2026 ||
        c == 0x00B7;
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

  static List<DanmakuComment> _ensureSorted(
    List<DanmakuComment> comments, {
    required bool copyIfSorted,
  }) {
    var alreadySorted = true;
    for (var i = 1; i < comments.length; i++) {
      if (comments[i].timestamp < comments[i - 1].timestamp) {
        alreadySorted = false;
        break;
      }
    }
    if (alreadySorted) {
      return copyIfSorted ? List<DanmakuComment>.of(comments) : comments;
    }
    return List<DanmakuComment>.of(comments)
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  static String _extractNumericSignature(String normalized) {
    final len = normalized.length;
    var firstStart = -1;
    var firstEnd = -1;
    StringBuffer? out;

    var i = 0;
    while (i < len) {
      final c = normalized.codeUnitAt(i);
      if (c >= 0x30 && c <= 0x39) {
        final start = i;
        i++;
        while (i < len) {
          final d = normalized.codeUnitAt(i);
          if (d < 0x30 || d > 0x39) break;
          i++;
        }
        if (firstStart == -1) {
          firstStart = start;
          firstEnd = i;
        } else {
          out ??= StringBuffer()..write(normalized.substring(firstStart, firstEnd));
          out.write(',');
          out.write(normalized.substring(start, i));
        }
      } else {
        i++;
      }
    }
    if (firstStart == -1) return '';
    if (out != null) return out.toString();
    return (firstStart == 0 && firstEnd == len)
        ? normalized
        : normalized.substring(firstStart, firstEnd);
  }

  static Map<int, int> _intBigrams(String text) {
    final counts = <int, int>{};
    final limit = text.length - 1;
    for (var i = 0; i < limit; i++) {
      final key = (text.codeUnitAt(i) << 16) | text.codeUnitAt(i + 1);
      final prev = counts[key];
      counts[key] = prev == null ? 1 : prev + 1;
    }
    return counts;
  }

  static double _intBigramDice(
    Map<int, int> a,
    int totalA,
    Map<int, int> b,
    int totalB,
  ) {
    final denominator = totalA + totalB;
    if (denominator <= 0) return 0.0;
    final smaller = a.length <= b.length ? a : b;
    final larger = a.length <= b.length ? b : a;
    var intersection = 0;
    for (final entry in smaller.entries) {
      final other = larger[entry.key];
      if (other != null) intersection += math.min(entry.value, other);
    }
    return (2.0 * intersection) / denominator;
  }
}

