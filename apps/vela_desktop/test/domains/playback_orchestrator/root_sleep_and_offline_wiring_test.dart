import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' as desktop;
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_gate.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/ui/workspace/offline_metadata_notice.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/models.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/view.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        kTestRuntimeConfig;

class _Probe extends StartupEnvironmentProbe {
  @override
  Future<StartupEnvironmentSnapshot> probe({
    VelaRuntimeConfig? runtimeConfig,
  }) async => const StartupEnvironmentSnapshot(status: StartupStatus.ready);
}

class _FeedClient extends HttpBangumiSearchClient {
  bool connected = false;

  @override
  Future<BangumiCalendarResult> fetchCalendar({
    Future<void>? abortTrigger,
  }) async => BangumiCalendarResult(
    days: connected
        ? const [
            BangumiCalendarDay(
              weekdayId: 1,
              weekdayCn: 'Monday',
              weekdayJa: '',
              weekdayEn: 'Monday',
              items: [
                BangumiSubjectCandidate(
                  id: 42,
                  name: 'Calendar title',
                  nameCn: '',
                ),
              ],
            ),
          ]
        : const [],
    status: connected ? BangumiFetchStatus.complete : BangumiFetchStatus.failed,
    issue: connected ? null : BangumiFetchIssue.timeout,
  );
}

class _Player extends VelaPlayerController {
  _Player(
    VelaDataDir data,
    ControlCenterFakeMediaProvider provider,
    HttpBangumiSearchClient client,
    DesktopLibrary library,
  ) : super(
        library: library,
        bangumiSearchClient: client,
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: library.history,
        dataDir: data,
      );
  int disposals = 0;
  @override
  void dispose() {
    disposals++;
    super.dispose();
  }
}

void main() {
  for (final denied in [false, true]) {
    testWidgets(
      'root replaces gate, shell and offline directory on sleep return denied=$denied',
      (tester) async {
        StartupTimingRecorder.instance.startMain();
        final temp = Directory.systemTemp.createTempSync('vela-root-');
        addTearDown(() => temp.deleteSync(recursive: true));
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
        final players = <_Player>[];
        final reply = Completer<http.Response>();
        final requests = <Uri>[];
        final owner = VelaPlayerController.createSleepRecovery(
          kTestRuntimeConfig,
          create: () {
            final client = HttpBangumiSearchClient(
              client: MockClient((request) {
                requests.add(request.url);
                return reply.future;
              }),
            );
            addTearDown(client.close);
            final library = DesktopLibrary(
              data,
              open: (_) async =>
                  throw const FileSystemException('Unreachable library'),
            );
            final player = _Player(
              data,
              ControlCenterFakeMediaProvider(),
              client,
              library,
            );
            players.add(player);
            return player;
          },
        );
        await tester.pumpWidget(
          desktop.VelaDesktopRoot(
            owner: owner,
            probe: _Probe(),
            shortcuts: ShortcutCoordinator(directory: temp),
            appearance: AppearanceStore(directory: temp),
            startupArgs: const ['--initial'],
          ),
        );
        await tester.pump();
        OfflineMetadataScope scope() =>
            tester.widget(find.byType(OfflineMetadataScope));
        void check(List<String> args) {
          final player = owner.value;
          final gate = tester.widget<StartupGate>(find.byType(StartupGate));
          final app = tester.widget<desktop.VelaDesktopApp>(
            find.byType(desktop.VelaDesktopApp),
          );
          expect(gate.key, ValueKey(player));
          expect(gate.disposeController, isFalse);
          expect(app.controller, same(player));
          expect(
            app.recentThumbCache,
            same(player.workspaceLibrary.thumbCache),
          );
          expect(app.disposeController, isFalse);
          expect(app.startupArgs, args);
          expect(
            player.library!.onSettingsRecovery,
            player.settingsStore.reload,
          );
          expect(player.settingsStore.startupRecovery, isNull);
          expect(scope().session, same(player.offlineSession));
          expect(
            OfflineMetadataScope.of(
              tester.element(find.byType(desktop.VelaDesktopApp)),
            ),
            same(scope()),
          );
        }

        check(['--initial']);
        final old = players.single;
        final returned = old.systemWatchAidsCoordinator.onSleepReturn!;
        final feed = BangumiDiscoveryStore.onFeed!;
        final source = _FeedClient();
        addTearDown(source.close);
        final discovery = BangumiDiscoveryStore(client: source);
        await discovery.refreshCalendar();
        await tester.pump();
        expect(scope().session.phase, ConnectionPhase.offline);
        final first = scope().session;
        expect(find.text('搜索片源'), findsOneWidget);
        await tester.tap(find.text('搜索片源'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.enterText(find.byType(EditableText).last, 'VelaQuery');
        await tester.pump();
        expect(find.text('在已装片源中搜索'), findsOneWidget);
        await tester.tap(find.text('在已装片源中搜索'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          find.byKey(const ValueKey<String>('stream-discovery-view')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(
              const ValueKey<String>('stream-discovery-search-field'),
            ),
            matching: find.text('VelaQuery'),
          ),
          findsOneWidget,
        );
        returned(denied);
        await tester.pump();
        await tester.pump();
        check([]);
        expect(scope().session, isNot(same(first)));
        returned(!denied);
        feed(BangumiFetchStatus.failed, BangumiFetchIssue.offline, null);
        await tester.pump();
        expect(players.length, 2);
        expect(old.disposals, 1);
        expect(scope().session.phase, ConnectionPhase.online);
        await discovery.refreshCalendar(forceRefresh: true);
        final title = ValueNotifier('Manual title');
        addTearDown(title.dispose);
        final navigator = tester.state<NavigatorState>(
          find.byType(Navigator).first,
        );
        unawaited(
          navigator.push<void>(
            PageRouteBuilder<void>(
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
              pageBuilder: (_, _, _) => ValueListenableBuilder<String>(
                valueListenable: title,
                builder: (_, text, _) => WorkDetailView(
                  model: WorkDetailViewModel(
                    workId: 'bangumi:42',
                    title: text,
                    resume: const WorkResumeViewData(
                      chapterKey: 'ep-1',
                      positionMs: 54000,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(scope().workId, 'bangumi:42');
        expect(scope().session.detailTitle, 'Manual title');
        expect(requests, isEmpty);
        expect(scope().session.phase, ConnectionPhase.offline);
        source.connected = true;
        await discovery.refreshCalendar(forceRefresh: true);
        await tester.pump();
        expect(scope().session.calendarSnapshot, ['Calendar title']);
        expect(scope().session.phase, ConnectionPhase.recovering);
        expect(requests.single.path, '/v0/subjects/42');
        title.value = 'Edited';
        await tester.pump();
        reply.complete(
          http.Response(
            '{"id":42,"type":2,"name":"Remote","summary":"Added","completed":false,"progress":0}',
            200,
            headers: {'content-type': 'application/json'},
          ),
        );
        await tester.pump();
        expect(scope().session.phase, ConnectionPhase.online);
        expect(scope().session.detailTitle, 'Edited');
        expect(scope().session.home?.synopsis, 'Added');
        expect(
          tester
              .widget<WorkDetailView>(find.byType(WorkDetailView))
              .model
              .resume
              .positionMs,
          54000,
        );
        expect(find.text('Edited'), findsOneWidget);
        navigator.pop();
        await tester.pump();
        await tester.pump();
        expect(scope().workId, isNot('bangumi:42'));
        expect(owner.value.recentWatch, isEmpty);
        expect(
          owner.value.streamPlaybackSession.sourceChapters.handlesNavigation,
          isFalse,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        for (final player in players) {
          await player.library!.close();
        }
        expect(players.map((p) => p.disposals), [1, 1]);
        expect(BangumiDiscoveryStore.onFeed, isNull);
      },
    );
  }
}
