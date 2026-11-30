import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

DanmakuComment _c({
  required String id,
  required int ms,
  required String text,
  String sourceId = 'danmu_api',
  DanmakuMode mode = DanmakuMode.scrollRtl,
  bool isSelf = false,
}) {
  return DanmakuComment(
    id: id,
    sourceId: sourceId,
    timestamp: Duration(milliseconds: ms),
    text: text,
    mode: mode,
    colorArgb: 0xFFFFFFFF,
    isSelf: isSelf,
  );
}

void main() {
  group('DanmakuDeduplicator', () {
    test('preserves 100% of self comments even with identical text/timestamp', () {
      final input = <DanmakuComment>[
        _c(id: 'ext-1', ms: 5000, text: '前方高能'),
        _c(id: 'self-1', ms: 5000, text: '前方高能', sourceId: 'user_local', isSelf: true),
        _c(id: 'ext-2', ms: 5200, text: '前方高能！'),
        _c(id: 'self-2', ms: 5200, text: '前方高能', sourceId: 'user_local', isSelf: true),
      ];

      final res = DanmakuDeduplicator.deduplicate(
        input,
        strength: DanmakuDedupStrength.aggressive,
      );

      final selfIds = res.comments.where((c) => c.isSelf).map((c) => c.id).toSet();
      expect(selfIds, <String>{'self-1', 'self-2'});
      expect(res.stats.selfPreservedCount, 2);
      expect(res.mergeCountsById.containsKey('self-1'), isFalse);
      expect(res.mergeCountsById.containsKey('self-2'), isFalse);
      expect(res.mergeCountsById['ext-1'], 2);
    });

    test('handles exact, near (fullwidth/elongation/slang), and cross-source jitter', () {
      final input = <DanmakuComment>[
        _c(id: 'a1', ms: 10000, text: '哈哈哈哈', sourceId: 'local_sidecar'),
        _c(id: 'a2', ms: 10800, text: '哈哈哈哈', sourceId: 'local_sidecar'), // exact
        _c(id: 'a3', ms: 11200, text: '哈哈哈哈哈！！！', sourceId: 'local_sidecar'), // near
        _c(id: 'a4', ms: 12600, text: '哈哈哈', sourceId: 'danmu_api'), // cross-source 2.6s
        _c(id: 'b1', ms: 20000, text: '2333', sourceId: 'local_sidecar'),
        _c(id: 'b2', ms: 22500, text: '２３３３３３', sourceId: 'danmu_api'), // cross-source + fullwidth
      ];

      final res = DanmakuDeduplicator.deduplicate(
        input,
        strength: DanmakuDedupStrength.standard,
      );

      expect(res.stats.exactMergedCount, greaterThanOrEqualTo(1));
      expect(res.stats.nearMergedCount, greaterThanOrEqualTo(1));
      expect(res.stats.crossSourceMergedCount, greaterThanOrEqualTo(2));
      expect(res.mergeCountsById['a1'], 4);
      expect(res.mergeCountsById['b1'], 2);
    });

    test('benchmark: 10,000-comment corpus meets latency, retention, and false-merge gates', () {
      final corpus = <DanmakuComment>[];
      final distinctControlIds = <String>{};
      var seq = 0;

      // 1) Controlled distinct pairs that MUST NOT false-merge (200 pairs = 400 items).
      const trickyPairs = <(String, String)>[
        ('第1集神回', '第2集神回'),
        ('这一段打10分', '这一段打9分'),
        ('好强啊', '好惨啊'),
        ('100分作品', '1000分作品'),
        ('ed好好听', 'op好好听'),
      ];
      for (var i = 0; i < 40; i++) {
        final baseMs = 1000 + i * 30000;
        for (var j = 0; j < trickyPairs.length; j++) {
          final pair = trickyPairs[j];
          final idA = 'ctrl-${seq++}';
          final idB = 'ctrl-${seq++}';
          distinctControlIds.add(idA);
          distinctControlIds.add(idB);
          corpus.add(_c(id: idA, ms: baseMs + j * 100, text: pair.$1));
          corpus.add(_c(id: idB, ms: baseMs + j * 100 + 200, text: pair.$2));
        }
      }

      // 2) Self comments scattered through the episode (20 items).
      for (var i = 0; i < 20; i++) {
        corpus.add(
          _c(
            id: 'self-$i',
            ms: 5000 + i * 40000,
            text: '前方高能名场面预警',
            sourceId: 'user_local',
            isSelf: true,
          ),
        );
      }

      // 3) Synthetic dense multi-source clusters (~9,580 items: ~50% duplicates).
      for (var slot = 0; slot < 2395; slot++) {
        final t = 2000 + slot * 500;
        final baseText = '名场面来袭弹幕测试片段号${slot % 97}';
        corpus.add(_c(id: 'c-${seq++}', ms: t, text: baseText, sourceId: 'local_sidecar'));
        corpus.add(_c(id: 'c-${seq++}', ms: t + 400, text: baseText, sourceId: 'local_sidecar'));
        corpus.add(_c(id: 'c-${seq++}', ms: t + 700, text: '$baseText！！！', sourceId: 'local_sidecar'));
        corpus.add(_c(id: 'c-${seq++}', ms: t + 2100, text: baseText, sourceId: 'danmu_api'));
      }

      expect(corpus.length, greaterThanOrEqualTo(10000));

      final offRes = DanmakuDeduplicator.deduplicate(
        corpus,
        strength: DanmakuDedupStrength.off,
      );
      final stdRes = DanmakuDeduplicator.deduplicate(
        corpus,
        strength: DanmakuDedupStrength.standard,
      );
      final aggRes = DanmakuDeduplicator.deduplicate(
        corpus,
        strength: DanmakuDedupStrength.aggressive,
      );

      // Latency gate: 10k comments must complete well within 300ms.
      expect(stdRes.stats.elapsedMicroseconds, lessThan(300 * 1000));
      expect(aggRes.stats.elapsedMicroseconds, lessThan(300 * 1000));

      // Retention rate gate: monotonic across off -> standard -> aggressive,
      // bounded within healthy deduplication band (no hardcoded item count).
      expect(offRes.stats.retentionRate, 1.0);
      expect(stdRes.stats.retentionRate, inInclusiveRange(0.20, 0.45));
      expect(aggRes.stats.retentionRate, lessThanOrEqualTo(stdRes.stats.retentionRate));

      // False-merge rate gate on controlled distinct pairs (< 1%).
      final survivingControls =
          stdRes.comments.where((c) => distinctControlIds.contains(c.id)).length;
      final falseMergeRate =
          (distinctControlIds.length - survivingControls) / distinctControlIds.length;
      expect(falseMergeRate, lessThan(0.01));

      // Self comments 100% preserved.
      expect(stdRes.stats.selfPreservedCount, 20);
      expect(stdRes.comments.where((c) => c.isSelf).length, 20);
    });

    test('DanmakuFilterConfig keeps legacy deduplicate flag and strength in sync', () {
      const cfg = DanmakuFilterConfig();
      expect(cfg.effectiveDedupStrength, DanmakuDedupStrength.standard);

      final offByBool = cfg.copyWith(deduplicate: false);
      expect(offByBool.effectiveDedupStrength, DanmakuDedupStrength.off);

      final aggByEnum = offByBool.copyWith(
        dedupStrength: DanmakuDedupStrength.aggressive,
      );
      expect(aggByEnum.deduplicate, isTrue);
      expect(aggByEnum.effectiveDedupStrength, DanmakuDedupStrength.aggressive);
    });
  });
}

