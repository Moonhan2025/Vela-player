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
      const WindowRectBounds(left: 0, top: 0, width: 899, height: 600),
      const WindowRectBounds(left: 0, top: 0, width: 900, height: 599),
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

    expect(resolve(1824, 1008), isNotNull);
    expect(resolve(1825, 1008), isNull);
    expect(resolve(1824, 1009), isNull);
    expect(resolve(0, -1), isNull);
    expect(resolve(-800, 0), isNull);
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
