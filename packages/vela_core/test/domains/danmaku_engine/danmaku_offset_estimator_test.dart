import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('independent noisy timelines', () {
    final offsets = [
      -120000,
      120000,
      -119975,
      119975,
      0,
      1,
      -1,
      351,
      -815,
      for (var i = 0; i < 60; i++)
        -120000 + 4000 * i + math.Random(7100 + i).nextInt(4000),
    ];
    final errorsMs = <int>[];
    for (final (i, offset) in offsets.indexed) {
      final seed = 70000 + i;
      test('seed $seed offset ${offset}ms', () {
        final (reference, target) = _sample(seed, offset);
        final result = DanmakuOffsetEstimator.estimate(
          reference: reference,
          target: target,
        );
        expect(result.accepted, isTrue, reason: result.reason);
        expect(result.confidence, inInclusiveRange(0.6, 1));
        expect(result.offsetSeconds, inInclusiveRange(-120, 120));
        expect(result.offsetSeconds, closeTo(offset / 1000, 0.5));
        final errorMs = ((result.offsetSeconds * 1000).round() - offset).abs();
        expect(errorMs, lessThanOrEqualTo(93));
        errorsMs.add(errorMs);
      });
    }
    tearDownAll(() {
      if (errorsMs.isEmpty) return;
      final mean = errorsMs.reduce((a, b) => a + b) / errorsMs.length;
      print(
        'Accepted ${errorsMs.length}/${offsets.length} noisy pairs, '
        'mean absolute error ${mean.toStringAsFixed(2)} ms, '
        'worst ${errorsMs.reduce(math.max)} ms',
      );
    });
  });

  test('trusted zero, exact endpoints and offset sign', () {
    for (final shift in [0, -120000, 120000, -37250, -26701, 91234]) {
      final result = DanmakuOffsetEstimator.estimate(
        reference: _bursts(),
        target: _bursts(delay: -shift),
      );
      expect(result.accepted, isTrue, reason: result.reason);
      expect(result.reason, isNull);
      expect(result.offsetSeconds, shift / 1000);
      expect(result.confidence, closeTo(1, 1e-8));
    }
  });

  test(
    'different laughter, high-energy phrases and traditional characters',
    () {
      final result = DanmakuOffsetEstimator.estimate(
        reference: _bursts(words: ['哈哈哈', '燃爆了', '主角登场']),
        target: _bursts(delay: 435, words: ['笑死了', '前方高能', '主角登場！']),
      );
      expect(result.accepted, isTrue, reason: result.reason);
      expect(result.offsetSeconds, -0.435);
    },
  );

  test('unrelated chatter includes the same keywords on both timelines', () {
    final (reference, target) = _sample(88037, -19789);
    const words = ['反转', '泪目', '哈哈', '前方高能', 'BGM', '名场面'];
    for (final (i, word) in words.indexed) {
      reference.add(_comment(8101 * i, word, 'primary', -i - 1));
      target.add(_comment(97000 - 7941 * i, word, 'secondary', -i - 1));
    }
    final result = DanmakuOffsetEstimator.estimate(
      reference: reference,
      target: target,
    );
    expect(result.accepted, isTrue, reason: result.reason);
    expect(result.offsetSeconds, closeTo(-19.789, 0.5));
  });

  group('safe refusal', () {
    test('an edit splits the episode into two incompatible clock offsets', () {
      const scenes = [
        18,
        34,
        77,
        88,
        123,
        141,
        152,
        217,
        261,
        299,
        343,
        388,
        448,
        511,
        539,
        623,
        684,
        727,
        735,
        799,
      ];
      for (final startMs in [0, 250]) {
        final times = [for (final s in scenes) s * 1000 + startMs];
        for (final cut in [4, 14, 16]) {
          final shifted = [
            for (final (i, t) in times.indexed)
              t + (i < cut ? 10000 : 30000) + (i % 3 - 1) * 80,
          ];
          // Negative jitter at an exact bucket edge splits the dominant
          // density peak for this one cut. It is rejected before word matching.
          _reject(
            _bursts(centers: times),
            _bursts(centers: shifted),
            reason: startMs == 0 && cut == 14
                ? 'lowConfidence'
                : 'conflictingOffsets',
          );
        }
      }
    });

    test('empty, too few samples, uniform density', () {
      _reject([], _bursts());
      _reject(_bursts(), []);
      _reject(_bursts().take(19).toList(), _bursts());
      final flat = [
        for (var i = 0; i < 100; i++)
          _comment(i * 1000, 'steady $i', 'flat', i),
      ];
      _reject(flat, flat, reason: 'noDensityVariation');
    });

    test('repetition creates competing density peaks', () {
      final periodic = _bursts(
        centers: [for (var i = 0; i < 100; i++) 3000 * i],
      );
      _reject(periodic, periodic, reason: 'ambiguousPeak');
    });

    test('unrelated episode with identical density', () {
      _reject(
        _bursts(),
        _bursts(words: ['风景', '日落']),
        reason: 'insufficientAnchors',
      );
    });

    test('shared vocabulary in conflicting order', () {
      _reject(
        _bursts(words: ['春天', '夏天', '秋天', '冬天']),
        _bursts(words: ['春天', '夏天', '冬天', '秋天']),
        reason: 'anchorDisagreement',
      );
    });

    test('only laughter across all peaks', () {
      _reject(
        _bursts(words: ['哈哈']),
        _bursts(words: ['23333']),
        reason: 'insufficientDiversity',
      );
    });

    test('multiple words in a single shared scene', () {
      final fragments = [
        for (var i = 0; i < 60; i++) _comment(150000 + i, 'word $i', 'a', i),
        for (var i = 0; i < 30; i++) _comment(183000 + i, 'other', 'a', i),
      ];
      _reject(fragments, fragments, reason: 'insufficientDiversity');
    });

    test('both sides beyond search limits, including near misses', () {
      for (final delay in [-152000, -120001, 120001, 133000]) {
        _reject(_bursts(), _bursts(delay: delay));
      }
    });

    test('one stray in-range reaction cannot rescue an out-of-range shift', () {
      final delayed = _bursts(delay: 120100);
      for (var i = 0; i < 10; i++) {
        delayed[i] = _comment(289940 + i, delayed[i].text, 's120100', i);
      }
      _reject(_bursts(), delayed, reason: 'outOfRange');
    });
  });
}

void _reject(
  List<DanmakuComment> reference,
  List<DanmakuComment> target, {
  String? reason,
}) {
  final result = DanmakuOffsetEstimator.estimate(
    reference: reference,
    target: target,
  );
  expect(result.accepted, isFalse);
  expect(result.confidence, 0);
  expect(result.offsetSeconds, 0);
  expect(result.reason, reason ?? isNotNull);
}

DanmakuComment _comment(int time, String text, String source, int id) =>
    DanmakuComment(
      id: '$source-$id',
      sourceId: source,
      timestamp: Duration(milliseconds: time),
      text: text,
      mode: DanmakuMode.scrollRtl,
      colorArgb: 0xffffffff,
    );

List<DanmakuComment> _bursts({
  int delay = 0,
  List<int> centers = const [
    170000,
    184230,
    223500,
    240000,
    248090,
    261000,
    283300,
    317000,
  ],
  List<String> words = const ['哈哈', '高能', '反转', '泪目'],
}) => [
  for (final (i, t) in centers.indexed)
    for (var j = 0; j < 10; j++)
      _comment(t + delay + j, words[i % words.length], 's$delay', 10 * i + j),
];

/// Independent audience samples. Only the underlying scene timings, their
/// intensity and reaction categories are shared. Each stream loses a different
/// contiguous block and receives unrelated off-scene traffic.
(List<DanmakuComment>, List<DanmakuComment>) _sample(int seed, int offset) {
  final scenes = math.Random(seed);
  var center = 150000;
  const words = [
    ('哈哈哈哈！', '笑死我了'),
    ('前方高能', '燃爆了'),
    ('名场面', '名場面！'),
    ('神反转', '逆转了'),
    ('泪目', '破防了'),
    ('BGM！', 'ｂｇｍ'),
  ];
  final events = [
    for (var i = 0; i < 42; i++)
      (
        center += 7000 + scenes.nextInt(25000),
        6 + scenes.nextInt(21),
        words[scenes.nextInt(words.length)],
      ),
  ];
  List<DanmakuComment> audience(bool target) {
    final random = math.Random(seed * 17 + (target ? 1 : 0));
    final source = target ? 'secondary' : 'primary';
    final gap = (target ? 21 : 0) + random.nextInt(15);
    final gapLength = 3 + random.nextInt(4);
    final scale = target == seed.isEven ? 0.3 + random.nextDouble() * 0.4 : 1.0;
    final comments = <DanmakuComment>[];
    void react(int t, String text) {
      comments.add(
        _comment(t - (target ? offset : 0), text, source, comments.length),
      );
    }

    for (final (index, (time, intensity, word)) in events.indexed) {
      if (index >= gap && index < gap + gapLength) continue;
      final count = (intensity * scale * (0.8 + random.nextDouble() * 0.4))
          .round();
      final reactionDelay = random.nextInt(251) - 125;
      for (var j = 0; j < count; j++) {
        react(
          time + reactionDelay + random.nextInt(741) - 370,
          target ? word.$2 : word.$1,
        );
      }
    }
    final noise = (comments.length * (0.15 + random.nextDouble() * 0.3))
        .round();
    for (var i = 0; i < noise; i++) {
      react(130000 + random.nextInt(center - 130000), 'noise $source $i');
    }
    comments.shuffle(random);
    return comments;
  }

  return (audience(false), audience(true));
}
