import 'package:flutter/scheduler.dart' show FrameCallback;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'chromatic_theme_and_motion_integration_test.dart' show mountChromaticShell;

class _CountingBinding extends AutomatedTestWidgetsFlutterBinding {
  bool track = false;
  int scheduled = 0;
  int executed = 0;

  @override
  void addPostFrameCallback(FrameCallback callback, {String debugLabel = 'callback'}) {
    if (track && StackTrace.current.toString().contains('._scheduleStageSync ')) {
      scheduled++;
      super.addPostFrameCallback((time) {
        executed++;
        callback(time);
      }, debugLabel: debugLabel);
      return;
    }
    super.addPostFrameCallback(callback, debugLabel: debugLabel);
  }
}

void main() {
  final binding = _CountingBinding();
  testWidgets('coalesce build and layout stage sync in each resize frame', (t) async {
    final app = await mountChromaticShell(t);
    final host = find.byWidgetPredicate(
      (w) => w is ListenableBuilder && identical(w.listenable, app.player),
    );
    expect(host, findsWidgets);
    final counts = <int>[];
    for (final width in [1260.0, 1220.0, 1280.0]) {
      await binding.setSurfaceSize(Size(width, 900));
      // Model one incoming shell notification alongside a real constraint change.
      for (final element in host.evaluate().toList()) {
        element.markNeedsBuild();
      }
      binding.scheduled = binding.executed = 0;
      binding.track = true;
      await t.pump(const Duration(milliseconds: 16));
      binding.track = false;
      debugPrint('RESIZE width=$width callbacks=${binding.scheduled} ran=${binding.executed}');
      expect(binding.scheduled, greaterThan(0), reason: 'probe did not see stage callback');
      expect(binding.executed, binding.scheduled);
      counts.add(binding.executed);
    }
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 3));
    expect(counts, [1, 1, 1], reason: 'one post-frame read per resize frame');
  });
}
