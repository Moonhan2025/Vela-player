// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/ui/control_center/general_update_pane.dart';
import 'package:vela_desktop/src/ui/update_notice.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';

// Only the controller commands are synthetic. Exercise both real surfaces.
class _Commands extends VelaSelfUpdateController {
  _Commands() : super(settings: AppSettingsStore(persistToDisk: false));

  @override
  final VelaReleaseInfo release = VelaReleaseInfo(
    tagName: 'v1.0.0',
    version: SemanticVersion.tryParse('v1.0.0')!,
    htmlUrl: 'https://example.invalid/release',
  );
  @override
  final ValueNotifier<UpdateProgressSnapshot> progress = ValueNotifier(
    const UpdateProgressSnapshot(phase: UpdatePhase.idle),
  );
  final selections = <int>[];

  @override
  bool get canPause => progress.value.phase == UpdatePhase.downloading;

  @override
  Future<void> load() async {}
  @override
  Future<void> check() async => show(UpdatePhase.available);

  void show(UpdatePhase phase, [UpdateDownloadStep? step]) {
    progress.value = UpdateProgressSnapshot(
      phase: phase,
      origin: UpdatePackageOrigin.remoteRelease,
      targetVersion: release.tagName,
      downloadStep: step,
    );
  }

  void transfer(int index, DownloadRouteReason reason, {int count = 3}) {
    progress.value = progress.value.copyWith(
      phase: UpdatePhase.downloading,
      downloadStep: UpdateDownloadStep.transfer,
      receivedBytes: 1048576,
      totalBytes: 2097152,
      bytesPerSecond: 524288,
      route: DownloadRouteNotice(
        index: index,
        count: count,
        reason: reason,
        offset: 524288,
        select: count == 1
            ? null
            : (choice) {
                selections.add(choice);
                transfer(choice, DownloadRouteReason.manual);
                return true;
              },
      ),
    );
  }

  @override
  Future<void> updateNow({required bool Function() mayRestart}) async {
    show(UpdatePhase.downloading, UpdateDownloadStep.manifest);
  }

  @override
  void pause() {
    progress.value = progress.value.copyWith(phase: UpdatePhase.paused);
  }

  @override
  void dispose() {
    progress.dispose();
    super.dispose();
  }
}

class _Player extends ChangeNotifier implements VelaPlayerController {
  _Player(this.selfUpdate);
  @override
  final _Commands selfUpdate;
  @override
  final ValueNotifier<MediaOpeningState> openingMediaNotifier = ValueNotifier(
    const MediaOpeningState(),
  );
  @override
  bool get mediaVisible => false;
  @override
  WindowStateSnapshot get windowState => const WindowStateSnapshot();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<_Commands> _mount(WidgetTester tester, bool notice) async {
  final update = _Commands();
  final player = _Player(update);
  addTearDown(update.dispose);
  addTearDown(player.dispose);
  addTearDown(player.openingMediaNotifier.dispose);
  final child = notice
      ? WorkspaceUpdateNotice(
          controller: player,
          obscured: false,
          preview: false,
          autoCheck: true,
          dismissPreview: () {},
          onSettings: () {},
        )
      : GeneralUpdatePane(controller: update);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
  if (notice) {
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即更新'));
    await tester.pump();
    expect(update.progress.value.downloadStep, UpdateDownloadStep.manifest);
  } else {
    update.show(UpdatePhase.downloading, UpdateDownloadStep.manifest);
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  return update;
}

void main() {
  for (final notice in [false, true]) {
    final surface = notice ? 'notice' : 'settings';
    final picker = find.byKey(const ValueKey('download-route-picker'));

    testWidgets(
      '$surface keeps live bytes, reasons and manual choice together',
      (tester) async {
        await tester.binding.setSurfaceSize(
          notice ? const Size(390, 600) : const Size(540, 760),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final update = await _mount(tester, notice);
        expect(picker, findsNothing);

        update.show(UpdatePhase.downloading, UpdateDownloadStep.sampling);
        await tester.pump();
        expect(find.textContaining('检查候选线路'), findsOneWidget);
        expect(picker, findsNothing);
        update.transfer(0, DownloadRouteReason.initial);
        await tester.pumpAndSettle();
        expect(find.text('镜像 1'), findsOneWidget);
        expect(find.text('已选线路'), findsOneWidget);
        expect(find.textContaining('1.0 / 2.0 MB'), findsOneWidget);
        expect(find.textContaining('512.0 KB/s'), findsOneWidget);
        expect(find.byKey(const ValueKey('update-source-hit')), findsNothing);

        update.transfer(1, DownloadRouteReason.slow);
        await tester.pumpAndSettle();
        expect(find.text('持续低速，已换线'), findsOneWidget);
        expect(find.text('镜像 2'), findsOneWidget);
        expect(picker, findsOneWidget);
        await tester.ensureVisible(picker);
        await tester.pumpAndSettle();
        await tester.tap(picker);
        await tester.pumpAndSettle();
        await tester.tap(find.text('官方直连').last);
        await tester.pumpAndSettle();
        expect(update.selections, [2]);
        expect(find.text('手动选择'), findsOneWidget);
        expect(find.text('官方直连'), findsOneWidget);
        expect(find.text('持续低速，已换线'), findsNothing);
        expect(find.textContaining('1.0 / 2.0 MB'), findsOneWidget);

        update.show(UpdatePhase.verifying);
        await tester.pump();
        expect(picker, findsNothing);
        expect(find.text('手动选择'), findsNothing);
        expect(find.textContaining('KB/s'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('$surface shows a direct route without suggesting a switch', (
      tester,
    ) async {
      final update = await _mount(tester, notice);
      update.transfer(0, DownloadRouteReason.initial, count: 1);
      await tester.pumpAndSettle();
      expect(find.text('官方直连'), findsOneWidget);
      expect(picker, findsNothing);
      update.pause();
      await tester.pump();
      expect(find.text('官方直连'), findsNothing);
      expect(find.textContaining('已暂停'), findsOneWidget);
      expect(find.text('1.0 MB'), findsOneWidget);
      expect(find.textContaining('KB/s'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
