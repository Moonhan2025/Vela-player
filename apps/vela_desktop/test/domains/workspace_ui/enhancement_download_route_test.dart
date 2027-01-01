// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/control_center/download_route_picker.dart';
import 'package:vela_desktop/src/ui/control_center/managed_enhancement_widgets.dart';

const _button = ValueKey('download-route-picker');

DownloadRouteNotice _notice(
  int index,
  DownloadRouteReason reason, {
  int count = 3,
  bool Function(int)? select,
}) => DownloadRouteNotice(
  index: index,
  count: count,
  offset: 256,
  reason: reason,
  select: select,
);

void main() {
  testWidgets('compact menu offers only numbered alternatives and official', (
    tester,
  ) async {
    final selected = <int>[];
    final notice = _notice(
      1,
      DownloadRouteReason.slow,
      select: (index) {
        selected.add(index);
        return true;
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 168,
            child: DownloadRoutePicker(notice: notice),
          ),
        ),
      ),
    );
    expect(find.text('镜像 2'), findsOneWidget);
    expect(find.text('持续低速，已换线'), findsOneWidget);
    await tester.tap(find.byKey(_button));
    await tester.pumpAndSettle();
    expect(find.text('镜像 1'), findsOneWidget);
    await tester.tap(find.text('官方直连'));
    await tester.pumpAndSettle();
    expect(selected, [2]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('picker drops a menu opened by an earlier component', (
    tester,
  ) async {
    final calls = <int>[];
    Widget view(int n) => MaterialApp(
      home: Scaffold(
        body: DownloadRoutePicker(
          notice: _notice(
            0,
            DownloadRouteReason.initial,
            select: (i) {
              calls.add(n);
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pumpWidget(view(1));
    await tester.tap(find.byKey(_button));
    await tester.pumpAndSettle();
    await tester.pumpWidget(view(2));
    await tester.tap(find.text('官方直连'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
  });

  testWidgets('route, speed and controls follow task phase', (tester) async {
    var paused = 0;
    var resumed = 0;
    var retries = 0;
    var cancelled = 0;
    Future<void> render(
      EnhancementDownloadPhase phase,
      DownloadRouteNotice route,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 340,
                child: DownloadProgressCard(
                  downloadState: EnhancementDownloadTaskState(
                    phase: phase,
                    receivedBytes: 256,
                    totalBytes: 8192,
                    speedBytesPerSec: route.index < 0 ? 0 : 16384,
                    route: route,
                  ),
                  onPause: () async {
                    paused++;
                  },
                  onResume: () async {
                    resumed++;
                  },
                  onRetry: () async {
                    retries++;
                  },
                  onCancel: () async {
                    cancelled++;
                  },
                ),
              ),
            ),
          ),
        ),
      );
      if (phase == EnhancementDownloadPhase.verifying) {
        // Indeterminate verification keeps animating until the hash finishes.
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          isNull,
        );
      } else {
        await tester.pumpAndSettle();
      }
    }

    const active = EnhancementDownloadPhase.downloading;
    await render(active, _notice(-1, DownloadRouteReason.sampling));
    expect(find.text('正在测速'), findsOneWidget);
    expect(find.byKey(_button), findsNothing);
    expect(find.textContaining('/s'), findsNothing);
    await render(active, _notice(0, DownloadRouteReason.initial, count: 1));
    expect(find.text('官方直连'), findsOneWidget);
    expect(find.byKey(_button), findsNothing);
    final route = _notice(1, DownloadRouteReason.manual, select: (_) => true);
    await render(active, route);
    expect(find.text('手动选择'), findsOneWidget);
    expect(find.textContaining('256 B / 8.0 KiB · 16.0 KiB/s'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('managed-download-pause')));
    await render(EnhancementDownloadPhase.paused, route);
    expect(find.byType(DownloadRoutePicker), findsNothing);
    expect(find.textContaining('/s'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('managed-download-resume')));
    await tester.tap(find.byKey(const ValueKey('managed-download-cancel')));
    await render(EnhancementDownloadPhase.verifying, route);
    expect(find.byType(DownloadRoutePicker), findsNothing);
    await render(EnhancementDownloadPhase.failed, route);
    await tester.tap(find.byKey(const ValueKey('managed-download-retry')));
    await render(EnhancementDownloadPhase.completed, route);
    expect(find.byType(DownloadRoutePicker), findsNothing);
    expect([paused, resumed, retries, cancelled], [1, 1, 1, 1]);
    expect(tester.takeException(), isNull);
  });
}
