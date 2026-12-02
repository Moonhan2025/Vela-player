import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('PlaybackClockPll', () {
    test('returns Duration.zero before initialization', () {
      final pll = PlaybackClockPll();
      expect(pll.positionAt(0), Duration.zero);
      expect(pll.positionAt(500000), Duration.zero);
    });

    test('hardSync extrapolates linearly while playing and holds when paused', () {
      final pll = PlaybackClockPll();
      pll.hardSync(
        position: const Duration(seconds: 10),
        monotonicElapsedUs: 1000000,
        rate: 1.0,
        isPlaying: true,
        duration: const Duration(minutes: 24),
      );

      expect(pll.positionAt(1000000), const Duration(seconds: 10));
      expect(
        pll.positionAt(1250000),
        const Duration(seconds: 10, milliseconds: 250),
      );

      // Pause holds position steady regardless of elapsed wall-clock time.
      pll.hardSync(
        position: const Duration(seconds: 10, milliseconds: 250),
        monotonicElapsedUs: 1250000,
        rate: 1.0,
        isPlaying: false,
        duration: const Duration(minutes: 24),
      );
      expect(
        pll.positionAt(2250000),
        const Duration(seconds: 10, milliseconds: 250),
      );
    });

    test('stays strictly monotonically non-decreasing under 120Hz jittery samples', () {
      final pll = PlaybackClockPll();
      const duration = Duration(minutes: 24);
      const frameUs = 8333; // ~120 Hz

      var tUs = 0;
      pll.hardSync(
        position: const Duration(seconds: 5),
        monotonicElapsedUs: tUs,
        rate: 1.0,
        isPlaying: true,
        duration: duration,
      );

      var prev = pll.positionAt(tUs);
      // Alternate negative (-35ms) and positive (+25ms) sample jitter every
      // 4 frames (~33ms), simulating noisy mpv time-pos updates.
      for (var frame = 1; frame <= 360; frame++) {
        tUs += frameUs;
        if (frame % 4 == 0) {
          final truePosUs = 5000000 + tUs;
          final jitterUs = (frame % 8 == 0) ? -35000 : 25000;
          pll.updateSample(
            samplePosition: Duration(microseconds: truePosUs + jitterUs),
            monotonicElapsedUs: tUs,
            rate: 1.0,
            isPlaying: true,
            duration: duration,
          );
        }
        final current = pll.positionAt(tUs);
        expect(
          current >= prev,
          isTrue,
          reason: 'Backward jump at frame $frame: $prev -> $current',
        );
        prev = current;
      }
    });

    test('converges smoothly toward steady true sample without jumping backward', () {
      final pll = PlaybackClockPll(
        hardSyncThreshold: const Duration(milliseconds: 120),
        convergenceTimeConstant: const Duration(milliseconds: 220),
      );

      pll.hardSync(
        position: const Duration(seconds: 10),
        monotonicElapsedUs: 0,
        rate: 1.0,
        isPlaying: true,
        duration: const Duration(minutes: 24),
      );

      // Advance 100ms -> PLL predicts 10.100s; sample reports 10.020s (-80ms drift).
      const t0 = 100000;
      final beforeUpdate = pll.positionAt(t0);
      expect(beforeUpdate, const Duration(seconds: 10, milliseconds: 100));

      pll.updateSample(
        samplePosition: const Duration(seconds: 10, milliseconds: 20),
        monotonicElapsedUs: t0,
        rate: 1.0,
        isPlaying: true,
        duration: const Duration(minutes: 24),
      );

      // Continuity right at t0 (no backward snap from 10.100s to 10.020s).
      expect(pll.positionAt(t0), beforeUpdate);

      // After 1 time constant (220ms), error (~80ms) decays to ~29ms.
      const t1 = t0 + 220000;
      final p1 = pll.positionAt(t1);
      expect(p1 >= beforeUpdate, isTrue);
      final errorAt1TauMs =
          (p1 - const Duration(seconds: 10, milliseconds: 240))
              .inMilliseconds
              .abs();
      expect(errorAt1TauMs, lessThan(35));

      // After 6 time constants (1320ms), error converges to <= 1ms.
      const t2 = t0 + 1320000;
      final p2 = pll.positionAt(t2);
      final expected2 = const Duration(seconds: 11, milliseconds: 340);
      expect((p2 - expected2).inMilliseconds.abs(), lessThanOrEqualTo(1));
    });

    test('keeps display velocity positive even at slow playback rate (0.25x)', () {
      final pll = PlaybackClockPll();
      pll.hardSync(
        position: const Duration(seconds: 20),
        monotonicElapsedUs: 0,
        rate: 0.25,
        isPlaying: true,
        duration: const Duration(minutes: 24),
      );

      // At t = 400ms, PLL is at 20.100s. Sample comes in 100ms behind (20.000s).
      const t0 = 400000;
      var prev = pll.positionAt(t0);
      expect(prev, const Duration(seconds: 20, milliseconds: 100));

      pll.updateSample(
        samplePosition: const Duration(seconds: 20),
        monotonicElapsedUs: t0,
        rate: 0.25,
        isPlaying: true,
        duration: const Duration(minutes: 24),
      );

      for (var step = 1; step <= 60; step++) {
        final cur = pll.positionAt(t0 + step * 10000);
        expect(cur >= prev, isTrue, reason: 'Reversed at step $step');
        prev = cur;
      }
      expect(prev > const Duration(seconds: 20, milliseconds: 100), isTrue);
    });

    test('hard-syncs on >=120ms drift, backward seek, pause flip, and rate change', () {
      final pll = PlaybackClockPll(
        hardSyncThreshold: const Duration(milliseconds: 120),
      );
      const duration = Duration(minutes: 24);

      pll.hardSync(
        position: const Duration(seconds: 30),
        monotonicElapsedUs: 0,
        rate: 1.0,
        isPlaying: true,
        duration: duration,
      );

      // 1. Large forward drift (>= 120ms) -> hard-syncs immediately.
      pll.updateSample(
        samplePosition: const Duration(seconds: 30, milliseconds: 250),
        monotonicElapsedUs: 100000,
        rate: 1.0,
        isPlaying: true,
        duration: duration,
      );
      expect(
        pll.positionAt(100000),
        const Duration(seconds: 30, milliseconds: 250),
      );

      // 2. Large backward seek -> hard-syncs immediately.
      pll.updateSample(
        samplePosition: const Duration(seconds: 12),
        monotonicElapsedUs: 200000,
        rate: 1.0,
        isPlaying: true,
        duration: duration,
      );
      expect(pll.positionAt(200000), const Duration(seconds: 12));

      // 3. Rate change -> hard-syncs immediately.
      pll.updateSample(
        samplePosition: const Duration(seconds: 12, milliseconds: 120),
        monotonicElapsedUs: 300000,
        rate: 1.5,
        isPlaying: true,
        duration: duration,
      );
      expect(
        pll.positionAt(300000),
        const Duration(seconds: 12, milliseconds: 120),
      );
      expect(
        pll.positionAt(500000),
        const Duration(seconds: 12, milliseconds: 420),
      );

      // 4. Play -> Pause flip -> hard-syncs immediately.
      pll.updateSample(
        samplePosition: const Duration(seconds: 12, milliseconds: 400),
        monotonicElapsedUs: 500000,
        rate: 1.5,
        isPlaying: false,
        duration: duration,
      );
      expect(
        pll.positionAt(900000),
        const Duration(seconds: 12, milliseconds: 400),
      );
    });

    test('clamps output to [Duration.zero, duration] when duration > 0', () {
      final pll = PlaybackClockPll();
      pll.hardSync(
        position: const Duration(milliseconds: -50),
        monotonicElapsedUs: 0,
        rate: 1.0,
        isPlaying: true,
        duration: const Duration(seconds: 10),
      );
      expect(pll.positionAt(0), Duration.zero);

      // Extrapolation past duration is clamped to duration.
      expect(
        pll.positionAt(15000000),
        const Duration(seconds: 10),
      );

      // When duration == Duration.zero, output is clamped >= Duration.zero only.
      pll.hardSync(
        position: const Duration(seconds: 100),
        monotonicElapsedUs: 20000000,
        rate: 1.0,
        isPlaying: true,
      );
      expect(pll.positionAt(25000000), const Duration(seconds: 105));
    });
  });
}
