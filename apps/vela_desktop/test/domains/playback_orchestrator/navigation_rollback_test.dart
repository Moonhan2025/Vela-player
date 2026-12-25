import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show VelaDesktopApp;
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart' show StreamRuleRoute;
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import '../../stream_session_binding_test.dart' show streamFixtures;
import '../catalog_metadata/fixtures/episode_catalog.dart' show root, temp;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final old = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
    );
    addTearDown(() {
      StreamRuleRoute.clear();
      VelaNetworkSettingsStore.instance = old;
    });
  });
  testWidgets('RT5-R4-01 rejected navigation keeps EP02 as the source picker and retry target', (tester) async {
    final f = streamFixtures;
    final h = (await tester.runAsync(() => f.start()))!;
    try {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      final rule = f.rule(name: 'locked', host: 'alpha');
      final base = f.intent(rules: [rule]);
      final first = StreamPlayIntent(
        workId: base.workId,
        chapters: base.chapters,
        selectedEpisode: base.selectedEpisode,
        rules: [rule],
        autoSelectSource: false,
        manualRuleId: rule.document.id,
        manualWorkIndex: 0,
        manualWorkKeyword: 'Target Work',
      );
      expect((await tester.runAsync(() => f.open(h, first)))!.opened, isTrue);
      final binding = h.controller.streamPlaybackSession.streamSessionBinding;
      await tester.pumpWidget(VelaDesktopApp(controller: h.controller, disposeController: false));
      await VelaNetworkSettingsStore.instance.mutate(
        (s) => s.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct),
      );
      final next = first.chapters.last.episode;
      await binding.openLogicalEpisode(next, automatic: false);
      expect(binding.navigationResult.value?.outcome, StreamSessionOutcome.selectionRequired);
      expect(binding.confirmedIntent?.selectedEpisode, first.selectedEpisode);
      expect(binding.lastIntent?.selectedEpisode, next);
      expect((await binding.retryLast()).outcome, StreamSessionOutcome.selectionRequired);
      expect(binding.lastIntent?.selectedEpisode, next);
      expect(h.backend.openRequests, hasLength(1));
      expect(h.leases.released, isEmpty);
      await tester.pump();
      await tester.tap(find.text('确认季集 / 换源'));
      await tester.pump();
      final picker = tester.widget<WorkSourceProbeSheet>(find.byType(WorkSourceProbeSheet));
      expect(picker.target?.episodeNumber, 2);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      // Drain SQLite callbacks queued in the widget zone while closing.
      var closed = false;
      late final Future<void> close;
      await tester.runAsync(() async {
        close = h.close().whenComplete(() => closed = true);
      });
      for (var i = 0; i < 200 && !closed; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(closed, isTrue);
      await tester.runAsync(() => close);
      await tester.binding.setSurfaceSize(null);
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  test('RT5-R4-02 automatic source loses its lease on a rule-only route change', () async {
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    final gate = Completer<LogicalEpisodeKey?>();
    final intent = f.intent(
      rules: [f.rule(name: 'auto', host: 'alpha')],
      chapters: [
        f.chapter(catalogId: 801, episodeNumber: 1, title: '第二季 第1集', resolveLocal: () => gate.future),
      ],
    );
    final binding = h.controller.streamPlaybackSession.streamSessionBinding;
    final task = h.controller.openStreamPlay(intent);
    await f.wait(() => h.leases.issued == 1);
    await VelaNetworkSettingsStore.instance.mutate(
      (s) => s.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct),
    );
    final stillPending = binding.hasPendingOpen;
    gate.complete(null);
    expect((await task).opened, isFalse);
    expect(h.backend.openRequests, isEmpty);
    expect(stillPending, isFalse);
    await f.wait(() => h.leases.releaseCalls == 1);
    expect(h.leases.released, [1]);
  });

  testWidgets(
    'RT3-01 installed source mutates only its route during cold load',
    (tester) async {
      const saved = VelaNetworkSettings(
        proxyMode: VelaProxyMode.custom,
        customProxyUrl: 'http://proxy.invalid:8101',
        bangumiBaseUrl: root,
        streamRuleProxyMode: StreamRuleProxyMode.direct,
        streamSourceRoutes: {'other': StreamSourceNetworkRoute.proxy},
        bangumiImageFollowApi: true,
        bangumiAutoFallback: true,
        bangumiFallbackBaseUrl: 'https://alt.example.org',
      );
      final file = File('${temp().path}/network.json')
        ..writeAsStringSync(jsonEncode(saved.toJson()));
      final store = VelaNetworkSettingsStore.instance =
          VelaNetworkSettingsStore(filePath: file.path);
      final rule = streamFixtures.rule(name: 'alpha', host: 'alpha');
      await tester.binding.setSurfaceSize(const Size(1300, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final entry = const StreamRepositoryIndexParser()
          .parseJson(
            '[{"name":"alpha","version":"1","useNativePlayer":true,"antiCrawlerEnabled":false,"author":"fixture","lastUpdate":"2026-01-01"}]',
          )
          .entries
          .single;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamRepositoryView(
              model: StreamRepositoryViewModel(
                initialTab: StreamRepositoryTab.installed,
                installed: [
                  StreamRepositorySourceViewData(
                    repositoryId: 'a',
                    repositoryName: 'A',
                    entry: entry,
                    rule: rule,
                    duplicateHost: true,
                    deprecated: true,
                    installedVersion: '1',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('跟随全局').hitTestable());
      await tester.pumpAndSettle();
      // FakeAsync holds the disk completion until the dropdown callback has run.
      unawaited(store.load());
      expect(store.loading, isTrue);
      await tester.tap(find.text('强制直连').hitTestable().last);
      await tester.pumpAndSettle();
      for (var n = 0; n < 100; n++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        if (file.existsSync() &&
            file.readAsStringSync().contains(rule.document.id)) {
          break;
        }
      }
      final restarted = VelaNetworkSettingsStore(filePath: file.path);
      await tester.runAsync(restarted.load);
      expect(
        restarted.value.toJson(),
        saved
            .copyWith(
              streamSourceRoutes: {
                ...saved.streamSourceRoutes,
                rule.document.id: StreamSourceNetworkRoute.direct,
              },
            )
            .toJson(),
      );
    },
  );
}
