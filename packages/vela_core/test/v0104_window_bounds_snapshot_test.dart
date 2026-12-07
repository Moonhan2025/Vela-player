import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('Window minimum size constants & computeClampedMinWindowSize', () {
    test('exposes frozen logical minimum constants for normal and PiP modes', () {
      expect(kDefaultWindowMinLogicalWidth, 1280);
      expect(kDefaultWindowMinLogicalHeight, 720);
      expect(kPipWindowMinLogicalWidth, 640);
      expect(kPipWindowMinLogicalHeight, 360);
    });

    test('clamps high-DPI minimum physical bounds to monitor workArea', () {
      // 1920x1080 @ 150% with 60px taskbar -> workArea is 1920x1020.
      const hiDpiLaptop = MonitorWorkArea(
        left: 0,
        top: 0,
        width: 1920,
        height: 1020,
      );
      expect(
        computeClampedMinWindowSize(
          targetMinWidthPx: 1920,
          targetMinHeightPx: 1080,
          workArea: hiDpiLaptop,
        ),
        (width: 1920, height: 1020),
      );

      // Standard 1080p @ 100%.
      const desktop1080p = MonitorWorkArea(
        left: 0,
        top: 0,
        width: 1920,
        height: 1040,
      );
      expect(
        computeClampedMinWindowSize(
          targetMinWidthPx: 1280,
          targetMinHeightPx: 720,
          workArea: desktop1080p,
        ),
        (width: 1280, height: 720),
      );
    });
  });

  group('resolveRestorableWindowBounds lifting & clamping', () {
    const primary = MonitorWorkArea(left: 0, top: 0, width: 1920, height: 1040);
    const secondary = MonitorWorkArea(
      left: -1600,
      top: -400,
      width: 1600,
      height: 860,
    );

    test('lifts undersized legacy bounds and clamps origin back into workArea', () {
      // Legacy 900x600 near bottom-right corner of primary.
      final liftedPrimary = resolveRestorableWindowBounds(
        saved: const WindowRectBounds(
          left: 1500,
          top: 800,
          width: 900,
          height: 600,
        ),
        activeWorkAreas: const <MonitorWorkArea>[primary],
        minWidth: kPipWindowMinLogicalWidth,
        minHeight: kPipWindowMinLogicalHeight,
        liftMinWidth: kDefaultWindowMinLogicalWidth,
        liftMinHeight: kDefaultWindowMinLogicalHeight,
      );
      expect(
        liftedPrimary,
        const WindowRectBounds(left: 640, top: 320, width: 1280, height: 720),
      );

      // Still rejects bounds below minWidth/minHeight floor.
      expect(
        resolveRestorableWindowBounds(
          saved: const WindowRectBounds(
            left: 100,
            top: 100,
            width: 639,
            height: 400,
          ),
          activeWorkAreas: const <MonitorWorkArea>[primary],
          minWidth: kPipWindowMinLogicalWidth,
          minHeight: kPipWindowMinLogicalHeight,
          liftMinWidth: kDefaultWindowMinLogicalWidth,
          liftMinHeight: kDefaultWindowMinLogicalHeight,
        ),
        isNull,
      );
    });

    test('clamps negative-coordinate secondary monitor and high-DPI small workArea', () {
      final liftedSecondary = resolveRestorableWindowBounds(
        saved: const WindowRectBounds(
          left: -300,
          top: 200,
          width: 800,
          height: 500,
        ),
        activeWorkAreas: const <MonitorWorkArea>[secondary],
        minWidth: kPipWindowMinLogicalWidth,
        minHeight: kPipWindowMinLogicalHeight,
        liftMinWidth: kDefaultWindowMinLogicalWidth,
        liftMinHeight: kDefaultWindowMinLogicalHeight,
      );
      expect(
        liftedSecondary,
        const WindowRectBounds(
          left: -1280,
          top: -260,
          width: 1280,
          height: 720,
        ),
      );

      // High-DPI 1920x1080@150% workArea (1920x1020): lifted height never overflows taskbar.
      const hiDpi = MonitorWorkArea(left: 0, top: 0, width: 1920, height: 1020);
      final liftedHiDpi = resolveRestorableWindowBounds(
        saved: const WindowRectBounds(
          left: 100,
          top: 50,
          width: 1000,
          height: 700,
        ),
        activeWorkAreas: const <MonitorWorkArea>[hiDpi],
        minWidth: 960,
        minHeight: 540,
        liftMinWidth: 1920,
        liftMinHeight: 1080,
      );
      expect(
        liftedHiDpi,
        const WindowRectBounds(left: 0, top: 0, width: 1920, height: 1020),
      );
    });
  });

  group('WindowStateSnapshot.isPip equality & hashCode', () {
    test('treats differing isPip states as unequal with distinct hashCodes', () {
      const normal = WindowStateSnapshot(isStageVisible: true, isPip: false);
      const pip = WindowStateSnapshot(isStageVisible: true, isPip: true);

      expect(pip == normal, isFalse);
      expect(pip.hashCode == normal.hashCode, isFalse);
      expect(normal.copyWith(isPip: true), pip);
      expect(normal.copyWith(isPip: true).hashCode, pip.hashCode);
    });
  });
}
