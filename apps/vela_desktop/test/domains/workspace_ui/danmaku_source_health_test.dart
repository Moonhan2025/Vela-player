import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/danmaku_source_status_widgets.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController;

class _Managed extends DanmuApiSidecarClient {
  _Managed(http.Client transport)
    : super(httpClient: transport, baseEndpoint: 'http://127.0.0.1:9321');

  @override
  Future<bool> ensureSidecarAvailable() async => true;

  @override
  bool get isManagedRunning => true;

  @override
  String get adminToken => 'fixture';
}

Widget _wrap(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
    child: Scaffold(body: child),
  ),
);

void main() {
  testWidgets('a responding endpoint never advertises a candidate count', (
    tester,
  ) async {
    final endpoint = DanmakuSourceStatusSnapshot(
      sourceKey: 'endpoint:0',
      displayName: 'Service',
      enabled: true,
      state: DanmakuSourceHealthState.hit,
      hitCount: 5,
      updatedAt: DateTime.utc(2026),
    );
    await tester.pumpWidget(
      _wrap(DanmakuSourceStatusPanel(snapshots: [endpoint])),
    );
    expect(find.text('已响应'), findsOneWidget);
    expect(find.textContaining('命中'), findsNothing);
    await tester.pumpWidget(
      _wrap(DanmakuSourceStatusBadgeStrip(snapshots: [endpoint])),
    );
    expect(find.text('已响应'), findsOneWidget);
    expect(find.textContaining('命中'), findsNothing);
  });

  for (final mode in ['partial', 'quota', 'timeout']) {
    testWidgets('a $mode search cannot reuse earlier successful badges', (
      tester,
    ) async {
      var reads = 0;
      final client = _Managed(
        MockClient((request) async {
          if (request.url.path == '/_vela/admin/sources') {
            reads++;
            return http.Response('', 404);
          }
          final kw = request.url.queryParameters['keyword'];
          if (kw == 'First') return http.Response('{"animes":[]}', 200);
          if (mode == 'quota') return http.Response('', 429);
          if (mode == 'timeout') throw TimeoutException('fixture');
          return http.Response(
            '{"partial":true,"animes":[{"animeTitle":"Second","animeId":4}]}',
            200,
          );
        }),
      );
      final controller = createControlCenterTestController(
        danmakuPipeline: VelaDanmakuPipeline(sidecarClient: client),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _wrap(
          DanmakuSearchDialog(controller: controller, initialKeyword: 'First'),
        ),
      );
      await tester.pump();
      expect(reads, 1);
      expect(find.text('已响应'), findsOneWidget);
      expect(find.textContaining('命中'), findsNothing);
      await tester.enterText(find.byType(TextField), 'Second');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      expect(reads, 1);
      expect(find.text('已响应'), findsNothing);
      expect(
        find.byKey(const ValueKey('danmaku-dialog-source-statuses')),
        findsNothing,
      );
      expect(
        find.textContaining(switch (mode) {
          'partial' => '已显示可用结果',
          'quota' => '频繁',
          _ => '超时',
        }),
        findsWidgets,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('replacement search retires previous health readback', (
    tester,
  ) async {
    final previous = Completer<http.Response>();
    var reads = 0;
    final client = _Managed(
      MockClient((request) async {
        if (request.url.path == '/_vela/admin/sources') {
          if (++reads == 1) return previous.future;
          return http.Response(
            '{"apiVersion":1,"sources":[{"sourceKey":"current","state":"hit"}]}',
            200,
          );
        }
        final kw = request.url.queryParameters['keyword'];
        return http.Response(
          '{"animes":[{"animeId":3,"animeTitle":"$kw"}]}',
          200,
        );
      }),
    );
    final controller = createControlCenterTestController(
      danmakuPipeline: VelaDanmakuPipeline(sidecarClient: client),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      _wrap(
        DanmakuSearchDialog(controller: controller, initialKeyword: 'First'),
      ),
    );
    await tester.pump();
    expect(reads, 1);
    await tester.enterText(find.byType(TextField), 'Second');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(reads, 2);
    expect(find.text('current'), findsOneWidget);
    previous.complete(
      http.Response(
        '{"apiVersion":1,"sources":[{"sourceKey":"stale","state":"hit"}]}',
        200,
      ),
    );
    await tester.pump();
    expect(find.text('stale'), findsNothing);
    expect(find.text('current'), findsOneWidget);
  });

  testWidgets(
    'a long managed list stays bounded and scrolls to its last source',
    (tester) async {
      final rows = List.generate(
        12,
        (index) => DanmakuSourceStatusSnapshot(
          sourceKey: 'feed$index',
          providerManaged: true,
          displayName: 'Provider with a very long display name $index',
          enabled: true,
          state: DanmakuSourceHealthState.cooldown,
          updatedAt: DateTime.utc(2026),
        ),
      );
      const strip = ValueKey('strip');
      await tester.pumpWidget(
        _wrap(
          Center(
            child: SizedBox(
              width: 245,
              child: DanmakuSourceStatusBadgeStrip(key: strip, snapshots: rows),
            ),
          ),
        ),
      );
      expect(tester.getSize(find.byKey(strip)).height, lessThanOrEqualTo(58));
      expect(find.text('近期来源状态'), findsOneWidget);
      final last = find.byKey(const ValueKey('danmaku-source-badge-feed11'));
      await tester.ensureVisible(last);
      await tester.pump();
      expect(
        tester.getRect(find.byKey(strip)).contains(tester.getCenter(last)),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('loaded comments stay distinct from managed service status', (
    tester,
  ) async {
    final loaded = DanmakuSourceStatusSnapshot(
      sourceKey: 'archive',
      displayName: 'Archive',
      enabled: true,
      state: DanmakuSourceHealthState.hit,
      hitCount: 10,
      updatedAt: DateTime.utc(2026),
    );
    await tester.pumpWidget(
      _wrap(DanmakuSourceStatusBadgeStrip(snapshots: [loaded])),
    );
    expect(find.text('已加载的弹幕'), findsOneWidget);
    expect(find.text('Archive'), findsOneWidget);
    expect(find.text('近期来源状态'), findsNothing);
  });

  testWidgets('the dialog identifies managed sources from the existing query', (
    tester,
  ) async {
    var reads = 0;
    final client = _Managed(
      MockClient((request) async {
        if (request.url.path == '/_vela/admin/sources') {
          reads++;
          return http.Response(
            '{"apiVersion":1,"sources":['
            '{"sourceKey":"dandan","displayName":"Dandan","state":"timeout"},'
            '{"sourceKey":"renren","displayName":"Renren","state":"hit","hitCount":3}'
            ']}',
            200,
          );
        }
        return http.Response(
          '{"animes":[{"animeId":42,"animeTitle":"Koori","source":"renren"}]}',
          200,
        );
      }),
    );
    final controller = createControlCenterTestController(
      danmakuPipeline: VelaDanmakuPipeline(sidecarClient: client),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      _wrap(
        DanmakuSearchDialog(controller: controller, initialKeyword: 'Koori'),
      ),
    );
    await tester.pump();
    expect(reads, 1);
    expect(find.text('Koori'), findsWidgets);
    expect(find.text('Dandan'), findsOneWidget);
    expect(find.text('Renren'), findsOneWidget);
    expect(find.text('超时'), findsOneWidget);
    expect(find.text('命中 3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('endpoint-only health never implies a provider miss', (
    tester,
  ) async {
    final status = DanmakuSourceStatusSnapshot(
      sourceKey: 'endpoint:0',
      displayName: 'Service',
      enabled: true,
      state: DanmakuSourceHealthState.unqueried,
      updatedAt: DateTime.utc(2026),
    );
    await tester.pumpWidget(
      _wrap(DanmakuSourceStatusPanel(snapshots: [status])),
    );
    expect(find.textContaining('仅显示服务状态'), findsOneWidget);
    expect(find.text('未找到'), findsNothing);
    expect(find.text('重置来源状态'), findsOneWidget);
  });
}
