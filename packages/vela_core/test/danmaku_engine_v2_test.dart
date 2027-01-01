import 'dart:math';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('DanmakuCrossSourceAligner', () {
    final reference = <int>[
      for (final peak in [(8000, 13), (28000, 30), (42000, 9), (88000, 22)])
        for (var i = 0; i < peak.$2; i++) peak.$1 + 20 + i * 27,
    ];

    DanmakuAlignmentResult align(List<int> target, {
      List<int>? baseline,
      int? manual,
      DanmakuAlignmentConfig config = const DanmakuAlignmentConfig(),
    }) => DanmakuCrossSourceAligner.align(
      sourceId: 'target',
      referenceTimestampsMs: baseline ?? reference,
      targetTimestampsMs: target,
      manualOffsetMs: manual,
      config: config,
    );

    test('recovers positive, negative, zero, and off-grid shifts', () {
      for (final shift in [-8000, 0, 6000, 7351]) {
        final target = reference.reversed.map((time) => time + shift).toList();
        final aligned = align(target);
        expect(aligned.sourceId, 'target');
        expect(aligned.appliedOffsetMs, -shift, reason: 'target drift of $shift ms');
        expect(aligned.suggestedOffsetMs, -shift);
        expect(aligned.autoApplied, isTrue);
        expect(aligned.confidence, closeTo(1.0, 1e-9));
        expect(aligned.manualOverride, isFalse);
      }
    });

    test('includes the search endpoints when max lag is not a bucket multiple', () {
      final target = reference.map((time) => time - 7500).toList();
      final aligned = align(target, config: const DanmakuAlignmentConfig(maxLagMs: 7500));
      expect(aligned.autoApplied, isTrue);
      expect(aligned.appliedOffsetMs, 7500);
    });

    test('searches a wide lag range on a sparse waveform', () {
      final sparse = [
        for (final peak in [(10, 13), (7000, 30), (73000, 9), (900000, 22)])
          for (var i = 0; i < peak.$2; i++) peak.$1,
      ];
      final target = sparse.map((time) => time + 450000).toList();
      final aligned = align(target, baseline: sparse,
          config: const DanmakuAlignmentConfig(bucketMs: 1, maxLagMs: 1000000));
      expect(aligned.autoApplied, isTrue);
      expect(aligned.appliedOffsetMs, -450000);
    });

    test('correlates density under source volume differences and jitter', () {
      final target = <int>[
        for (final time in reference) ...[time + 12000, time + 12010],
        16200, 50000, 80000,
      ];
      final aligned = align(target);
      expect(aligned.autoApplied, isTrue);
      expect(aligned.appliedOffsetMs, closeTo(-12000, 500));
      expect(aligned.confidence, greaterThan(0.9));
    });

    test('fails open for noise, too few samples, and flat density', () {
      final random = Random(23);
      final noise = List<int>.generate(100, (_) => random.nextInt(200000));
      final noisy = align(noise);
      expect(noisy.autoApplied, isFalse);
      expect(noisy.appliedOffsetMs, 0);
      expect(noisy.confidence, lessThan(0.65));

      final few = align(reference.take(19).toList());
      expect(few.reason, 'insufficientSamples');
      expect(few.appliedOffsetMs, 0);
      expect(few.autoApplied, isFalse);

      final flat = List<int>.generate(40, (index) => index * 2000);
      expect(align(flat, baseline: flat).reason, 'noDensityVariation');
      expect(align(reference, config: const DanmakuAlignmentConfig(bucketMs: 0))
          .reason, 'invalidConfig');
    });

    test('rejects competing peaks with indistinguishable confidence', () {
      final target = <int>[
        for (final center in [10000, 40000])
          for (var i = 0; i < 20; i++) center + i,
      ];
      final baseline = [
        ...target.map((time) => time + 6000),
        ...target.map((time) => time - 6000),
      ];
      final repeated = align(target, baseline: baseline);
      expect(repeated.reason, 'ambiguousPeak');
      expect(repeated.appliedOffsetMs, 0);
      expect(repeated.autoApplied, isFalse);
    });

    test('manual offset takes priority even with no data or outside max lag', () {
      final withoutData = align([], manual: -1234567);
      expect(withoutData.appliedOffsetMs, -1234567);
      expect(withoutData.manualOverride, isTrue);
      expect(withoutData.autoApplied, isFalse);
      final shifted = align(reference.map((time) => time - 6000).toList(), manual: 0);
      expect(shifted.appliedOffsetMs, 0);
      expect(shifted.suggestedOffsetMs, 6000);
      expect(shifted.reason, 'manualOverride');
    });

    test('alignment models tolerate invalid JSON and can clear a reason', () {
      final config = DanmakuAlignmentConfig.fromJson({
        'bucketMs': 'fast', 'minConfidence': double.infinity,
        'maxLagMs': -1, 'minSourceCount': 12.5,
      });
      expect(config.toJson(), const DanmakuAlignmentConfig(maxLagMs: 0).toJson());
      expect(DanmakuAlignmentConfig.fromJson(config.copyWith(bucketMs: 1000).toJson())
          .bucketMs, 1000);
      final result = align([], manual: 6);
      expect(DanmakuAlignmentResult.fromJson(result.toJson()).toJson(), result.toJson());
      expect(result.copyWith(reason: null).reason, isNull);
      final malformed = DanmakuAlignmentResult.fromJson({'confidence': 2, 'reason': 3});
      expect(malformed.confidence, 1);
      expect(malformed.reason, isNull);
      expect(malformed.appliedOffsetMs, 0);
    });
  });

  group('DanmakuBurstClusterer', () {
    const comments = [
      DanmakuBurstSourceEntry(id: 'c', text: '哈哈哈！', timestampMs: 4010),
      DanmakuBurstSourceEntry(id: 'a', text: '哈哈哈哈', timestampMs: 10),
      DanmakuBurstSourceEntry(id: 'd', text: ' 哈哈 ', timestampMs: 4011),
      DanmakuBurstSourceEntry(id: 'z', text: '下一话', timestampMs: 10),
      DanmakuBurstSourceEntry(id: 'b', text: '哈哈！？', timestampMs: 20),
      DanmakuBurstSourceEntry(id: 'e', text: '哈哈哈', timestampMs: 4100),
    ];

    test('normalizes width, punctuation, case and common elongated slang', () {
      for (final example in {
        ' 哈哈哈哈！！ ': '哈哈', '哈哈哈': '哈哈', 'ＷＷｗｗｗｗ！': 'ww',
        '２３３３３３？': '233', '草草草': '草', '草草了事': '草草了事',
        '第 111 集': '第111集', ' Ａ ｎ ｉ ｍ ｅ。': 'anime',
      }.entries) {
        expect(DanmakuBurstClusterer.normalizeForBurst(example.key), example.value);
      }
    });

    test('merges at the inclusive boundary and preserves short groups and order', () {
      final result = DanmakuBurstClusterer.cluster(items: comments);
      expect(result.map((item) => item.displayText), ['哈哈哈哈 ×3', '下一话', ' 哈哈 ', '哈哈哈']);
      expect(result.first.representativeTimestampMs, 10);
      expect(result.first.repeatCount, 3);
      expect(result.first.sourceItemIds, ['a', 'b', 'c']);
      expect(() => result.first.sourceItemIds.add('new'), throwsUnsupportedError);
      expect(DanmakuBurstClusterer.cluster(items: comments.reversed.toList())
          .map((item) => item.toJson()), result.map((item) => item.toJson()));
    });

    test('only caps the multiplier in the display string', () {
      final result = DanmakuBurstClusterer.cluster(
        items: comments,
        config: const DanmakuBurstClusterConfig(maxDisplayMultiplier: 2),
      );
      expect(result.first.displayText, '哈哈哈哈 ×2');
      expect(result.first.repeatCount, 3);
    });

    test('passes disabled comments through in input order and ignores empty keys', () {
      final disabled = DanmakuBurstClusterer.cluster(
        items: comments, config: const DanmakuBurstClusterConfig(enabled: false),
      );
      expect(disabled.map((item) => item.displayText), comments.map((item) => item.text));
      expect(disabled.every((item) => item.repeatCount == 1), isTrue);
      final punctuation = [
        for (final entry in comments.take(3)) entry.copyWith(text: '?!', timestampMs: 0),
      ];
      expect(DanmakuBurstClusterer.cluster(items: punctuation), hasLength(3));
      expect(DanmakuBurstClusterer.cluster(items: []), isEmpty);
    });

    test('burst models decode malformed fields and round-trip', () {
      final config = DanmakuBurstClusterConfig.fromJson({
        'enabled': 'false', 'windowMs': '4', 'minClusterSize': -1,
        'maxDisplayMultiplier': 0,
      });
      expect(config.toJson(), const DanmakuBurstClusterConfig(
        minClusterSize: 2, maxDisplayMultiplier: 1,
      ).toJson());
      expect(config.copyWith(enabled: false).enabled, isFalse);
      final entry = comments.first.copyWith(text: 'new');
      expect(DanmakuBurstSourceEntry.fromJson(entry.toJson()).toJson(), entry.toJson());
      expect(DanmakuBurstSourceEntry.fromJson({'timestampMs': false}).timestampMs, 0);
      final burst = DanmakuBurstClusterer.cluster(items: comments).first.copyWith();
      expect(DanmakuBurstItem.fromJson(burst.toJson()).toJson(), burst.toJson());
      final malformed = DanmakuBurstItem.fromJson({'sourceItemIds': ['a', 4], 'repeatCount': 0});
      expect(malformed.sourceItemIds, ['a']);
      expect(malformed.repeatCount, 1);
    });
  });

  group('DanmakuMatchScorer', () {
    const input = DanmakuMatchScoreInput(
      queryTitle: '葬送的芙莉蓮 Season II',
      candidateTitle: '葬送的芙莉莲【第二季】',
      queryEpisode: 4,
      candidateEpisode: 4,
      mediaDurationMs: 1440000,
      candidateDurationMs: 1437000,
    );

    test('returns high, intermediate, and low confidence with named dimensions', () {
      final high = DanmakuMatchScorer.score(input);
      expect(high.titleScore, 1);
      expect(high.episodeScore, 1);
      expect(high.durationScore, greaterThan(0.98));
      expect(high.sourceScore, 0.7);
      expect(high.isHighConfidence, isTrue);
      expect(high.explanation, contains('episode=exact'));

      final intermediate = DanmakuMatchScorer.score(input.copyWith(
        candidateDurationMs: null, candidateEpisode: null,
      ));
      expect(intermediate.totalScore, inExclusiveRange(0.65, 0.82));
      expect(intermediate.isHighConfidence, isFalse);
      expect(intermediate.explanation, contains('duration=missing'));

      final low = DanmakuMatchScorer.score(input.copyWith(
        candidateTitle: '孤独摇滚', candidateEpisode: 5, candidateDurationMs: 400000,
      ));
      expect(low.totalScore, lessThan(0.3));
      expect(low.isHighConfidence, isFalse);
    });

    test('handles Roman numerals, Latin romanization and season conflicts', () {
      final romaji = DanmakuMatchScorer.score(input.copyWith(
        queryTitle: 'Ｙūｋｉ—Ｙｕｕｎａ Ⅱ', candidateTitle: 'Yuki Yuuna S02',
      ));
      expect(romaji.titleScore, 1);
      final otherSeason = DanmakuMatchScorer.score(input.copyWith(
        candidateTitle: '葬送的芙莉莲 3rd Season', hasHashMatch: true,
      ));
      expect(otherSeason.isHighConfidence, isFalse);
      expect(otherSeason.explanation, contains('season=conflict'));
      final otherEpisode = DanmakuMatchScorer.score(input.copyWith(
        candidateEpisode: 5, hasHashMatch: true,
      ));
      expect(otherEpisode.isHighConfidence, isFalse);
      expect(otherEpisode.explanation, contains('episode=conflict'));
    });

    test('part is independent of season and trailing sequel numbers', () {
      for (final (query, hit) in [
        ('魔法之旅 第2部分', '魔法之旅 Part.2'),
        ('魔法之旅 第二季 Part 2', '魔法之旅 S2 第2部分'),
        ('魔法之旅2', '魔法之旅Ⅱ'),
        ('魔法之旅 3', '魔法之旅 第三季'),
      ]) {
        final score = DanmakuMatchScorer.score(input.copyWith(
          queryTitle: query, candidateTitle: hit, candidateDurationMs: null,
        ));
        expect(score.titleScore, 1, reason: query);
        expect(score.isHighConfidence, isTrue);
      }
      expect(DanmakuMatchScorer.score(input.copyWith(
        queryTitle: '魔法之旅2', candidateTitle: '魔法之旅Ⅲ',
        queryAliases: ['魔法之旅3'], hasHashMatch: true,
      )).isHighConfidence, isFalse);
    });

    test('hash boosts a match and clamps source and total scores', () {
      final hashed = DanmakuMatchScorer.score(input.copyWith(
        candidateEpisode: null, candidateDurationMs: null, hasHashMatch: true,
      ));
      expect(hashed.isHighConfidence, isTrue);
      expect(hashed.explanation, contains('hashBonus=0.20'));
      final capped = DanmakuMatchScorer.score(input.copyWith(
        sourceReliability: 100, hasHashMatch: true,
      ));
      expect(capped.sourceScore, 1);
      expect(capped.totalScore, 1);
      final noTitle = DanmakuMatchScorer.score(const DanmakuMatchScoreInput(
        queryTitle: '!?', candidateTitle: '', sourceReliability: double.nan,
      ));
      expect(noTitle.titleScore, 0);
      expect(noTitle.sourceScore, 0.7);
    });

    test('score models round-trip and default invalid input', () {
      expect(DanmakuMatchScoreInput.fromJson(input.toJson()).toJson(), input.toJson());
      final malformed = DanmakuMatchScoreInput.fromJson({
        'queryTitle': 3, 'candidateEpisode': -1, 'mediaDurationMs': 0,
        'sourceReliability': -10, 'hasHashMatch': 'true',
      });
      expect(malformed.queryTitle, isEmpty);
      expect(malformed.candidateEpisode, isNull);
      expect(malformed.mediaDurationMs, isNull);
      expect(malformed.sourceReliability, 0);
      expect(malformed.hasHashMatch, isFalse);
      final score = DanmakuMatchScorer.score(input).copyWith(explanation: 'changed');
      expect(DanmakuMatchScore.fromJson(score.toJson()).toJson(), score.toJson());
      expect(DanmakuMatchScore.fromJson({'totalScore': 'high'}).totalScore, 0);
    });
  });
}
