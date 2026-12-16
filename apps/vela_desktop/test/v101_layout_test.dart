import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';

void main() {
  int limit(double w, double h, double font, double bottom) =>
      DanmakuLayoutEngine.balancedLimit(
        width: w,
        height: h,
        font: font,
        lineHeight: 1.35,
        area: .55,
        top: 16,
        lanes: 10,
        bottom: bottom,
      );
  test(
    'balanced density accounts for scale, subtitle margin and lane capacity',
    () {
      expect(limit(1920, 1080, 40, 162), 27);
      expect(limit(1920, 1080, 40, 0), 28);
      expect(limit(960, 540, 40, 81), lessThan(limit(960, 540, 20, 81)));
      expect(limit(0, 0, 40, 50), 4);
      expect(limit(3840, 2160, 80, 324), 27);
    },
  );
}
