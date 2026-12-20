import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  const primary = MonitorWorkArea(left: 0, top: 0, width: 1920, height: 1040);
  const secondary = MonitorWorkArea(
    left: -1600, top: -400, width: 1600, height: 860,
  );
  const saved = WindowRectBounds(
    left: -1500, top: -300, width: 1280, height: 720, maximized: true,
  );

  test('restores signed coordinates and maximized state on an active display', () {
    expect(WindowRectBounds.fromJson(saved.toJson()), saved);
    expect(resolveRestorableWindowBounds(
      saved: saved, activeWorkAreas: [primary, secondary],
    ), saved);
  });

  test('first start, a removed display and undersized bounds fall back', () {
    for (final bounds in [
      null,
      saved,
      const WindowRectBounds(left: 0, top: 0, width: 639, height: 600),
      const WindowRectBounds(left: 0, top: 0, width: 900, height: 359),
    ]) {
      expect(resolveRestorableWindowBounds(
        saved: bounds, activeWorkAreas: [primary],
      ), isNull);
    }
  });

  test('one display must contain a grabbable segment of the title bar', () {
    WindowRectBounds? resolve(int left, int top) {
      return resolveRestorableWindowBounds(
        saved: WindowRectBounds(left: left, top: top, width: 900, height: 600),
        activeWorkAreas: [primary],
      );
    }

    expect(resolve(1824, 1008),
        const WindowRectBounds(left: 1020, top: 440, width: 900, height: 600));
    expect(resolve(1825, 1008), isNull);
    expect(resolve(1824, 1009), isNull);
    expect(resolve(0, -1), isNull);
    expect(resolve(-800, 0), isNull);
  });

  test('both startup modes persist a fully visible normal rect without drift', () {
    for (final maximized in [false, true]) {
      for (final height in [1392, 1368]) {
        final area = MonitorWorkArea(left: 0, top: 0, width: 2560, height: height);
        var rect = WindowRectBounds(
          left: 756, top: 265, width: 2568, height: 1444, maximized: maximized,
        );
        for (var i = 0; i < 100; i++) {
          rect = resolveRestorableWindowBounds(
            saved: rect, activeWorkAreas: [area],
          )!;
          expect(rect, WindowRectBounds(
            left: 0, top: 0, width: 2560, height: height, maximized: maximized,
          ));
        }
      }
    }
  });

  test('uses the largest overlap across eligible screens and accepts legacy sizes', () {
    expect(resolveRestorableWindowBounds(
      saved: const WindowRectBounds(left: -1200, top: 0, width: 1500, height: 720),
      activeWorkAreas: [primary, secondary],
    ), const WindowRectBounds(left: -1500, top: -260, width: 1500, height: 720));
    const legacy = WindowRectBounds(left: 0, top: 0, width: 640, height: 360);
    expect(resolveRestorableWindowBounds(
      saved: legacy, activeWorkAreas: [primary],
    ), legacy);
  });

  test('corrupt stored coordinates fail validation', () {
    for (final raw in [
      null,
      {...saved.toJson()}..remove('maximized'),
      {...saved.toJson(), 'left': -1500.0},
      {...saved.toJson(), 'left': 0x7fffffff},
      {...saved.toJson(), 'width': -1},
    ]) {
      expect(() => WindowRectBounds.fromJson(raw), throwsFormatException);
    }
  });
}
