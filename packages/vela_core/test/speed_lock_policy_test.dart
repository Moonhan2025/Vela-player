import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('SpeedLockPolicy.isLocked', () {
    test('all combinations of slot and allow flag', () {
      expect(
        SpeedLockPolicy.isLocked(activeSlot: 0, allowSpeedWithEnhancement: false),
        isFalse,
      );
      expect(
        SpeedLockPolicy.isLocked(activeSlot: 0, allowSpeedWithEnhancement: true),
        isFalse,
      );
      expect(
        SpeedLockPolicy.isLocked(activeSlot: 1, allowSpeedWithEnhancement: false),
        isTrue,
      );
      expect(
        SpeedLockPolicy.isLocked(activeSlot: 3, allowSpeedWithEnhancement: true),
        isFalse,
      );
    });
  });

  group('SpeedLockPolicy.clampRate', () {
    test('locked enhancement clamps only rates above 1.0', () {
      for (final rate in <double>[1.25, 1.5, 2.0, 4.0]) {
        expect(
          SpeedLockPolicy.clampRate(
            rate,
            activeSlot: 2,
            allowSpeedWithEnhancement: false,
          ),
          1.0,
        );
      }
      for (final rate in <double>[0.5, 0.75, 1.0]) {
        expect(
          SpeedLockPolicy.clampRate(
            rate,
            activeSlot: 2,
            allowSpeedWithEnhancement: false,
          ),
          rate,
        );
      }
    });

    test('passthrough slot never clamps', () {
      expect(
        SpeedLockPolicy.clampRate(
          2.0,
          activeSlot: 0,
          allowSpeedWithEnhancement: false,
        ),
        2.0,
      );
    });

    test('allowed enhancement never clamps', () {
      expect(
        SpeedLockPolicy.clampRate(
          2.0,
          activeSlot: 1,
          allowSpeedWithEnhancement: true,
        ),
        2.0,
      );
    });
  });

  group('SpeedLockPolicy.shouldWarnSpeedDrops', () {
    bool warn({
      int activeSlot = 1,
      bool allow = true,
      double rate = 2.0,
      int drops = SpeedLockPolicy.frameDropWarningThreshold,
      int decDrops = 0,
      bool alreadyWarned = false,
    }) {
      return SpeedLockPolicy.shouldWarnSpeedDrops(
        activeSlot: activeSlot,
        allowSpeedWithEnhancement: allow,
        rate: rate,
        frameDropCount: drops,
        decoderFrameDropCount: decDrops,
        alreadyWarned: alreadyWarned,
      );
    }

    test('thresholds are conservative (30 output / 10 decoder drops)', () {
      expect(SpeedLockPolicy.frameDropWarningThreshold, 30);
      expect(SpeedLockPolicy.decoderFrameDropWarningThreshold, 10);
    });

    test('fires at either threshold while allowed, enhanced and >1x', () {
      expect(warn(), isTrue);
      expect(
        warn(drops: 0, decDrops: SpeedLockPolicy.decoderFrameDropWarningThreshold),
        isTrue,
      );
    });

    test('stays silent below both thresholds', () {
      expect(
        warn(
          drops: SpeedLockPolicy.frameDropWarningThreshold - 1,
          decDrops: SpeedLockPolicy.decoderFrameDropWarningThreshold - 1,
        ),
        isFalse,
      );
    });

    test('stays silent when not allowed, passthrough, at 1x, or already warned', () {
      expect(warn(allow: false), isFalse);
      expect(warn(activeSlot: 0), isFalse);
      expect(warn(rate: 1.0), isFalse);
      expect(warn(rate: 0.5), isFalse);
      expect(warn(alreadyWarned: true), isFalse);
    });
  });
}