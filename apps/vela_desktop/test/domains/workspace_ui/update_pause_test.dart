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

// UI only. Actual I/O and the lock are exercised by update_route_sampling_test.
class _Commands extends VelaSelfUpdateController {
  _Commands() : super(settings: AppSettingsStore(persistToDisk: false));

  @override
  final VelaReleaseInfo release = VelaReleaseInfo(
    tagName: 'v1.0.0',
    version: SemanticVersion.tryParse('v1.0.0')!,
    htmlUrl: 'https://example.invalid/release',
  );
  @override
  final ValueNotifier<UpdateProgressSnapshot> progress = ValueNotifier(const UpdateProgressSnapshot(phase: UpdatePhase.idle));
  final calls = <String>[];
  bool eligible = true;
  @override
  bool get canPause => eligible && progress.value.phase == UpdatePhase.downloading;

  @override
  Future<void> load() async {}
  @override
  Future<void> check() async => show('available');

  void show(String phase, [String? step]) {
    progress.value = UpdateProgressSnapshot.fromJson({
      'phase': phase,
      'origin': 'remoteRelease',
      'targetVersion': release.tagName,
      'downloadStep': step,
      'receivedBytes': 1048576,
      'totalBytes': 2097152,
      if (step == 'transfer') 'bytesPerSecond': 524288,
    });
  }

  @override
  Future<void> updateNow({required bool Function() mayRestart}) async {
    calls.add('updateNow');
    show('downloading', 'manifest');
  }

  @override
  void pause() {
    calls.add('pause');
    show('paused');
  }

  @override
  Future<void> resume() async {
    calls.add('resume');
    show('downloading', 'manifest');
  }

  @override
  void cancel() {
    calls.add('cancel');
    show('failed');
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
  final ValueNotifier<MediaOpeningState> openingMediaNotifier = ValueNotifier(const MediaOpeningState());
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
          controller: player, obscured: false, preview: false, autoCheck: true,
          dismissPreview: () {}, onSettings: () {},
        )
      : GeneralUpdatePane(controller: update);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
  if (notice) {
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即更新'));
    await tester.pump();
    expect(update.calls, ['updateNow']);
    update.calls.clear();
  } else {
    update.show('downloading', 'manifest');
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  return update;
}

void main() {
  for (final notice in [false, true]) {
    final surface = notice ? 'notice' : 'settings';
    testWidgets('$surface shows the real step and never guesses a route',
        (tester) async {
      final update = await _mount(tester, notice);
      expect(find.textContaining('校验清单'), findsOneWidget);
      update.show('downloading', 'sampling');
      await tester.pump();
      expect(find.textContaining('检查候选线路'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-source-hit')), findsNothing);
      expect(find.textContaining('/s'), findsNothing);
      update.show('downloading', 'transfer');
      await tester.pump();
      expect(find.textContaining('正在下载更新'), findsOneWidget);
      expect(find.textContaining('KB/s'), findsOneWidget);
      update.eligible = false;
      update.show('downloading', 'transfer');
      await tester.pump();
      expect(find.text('暂停下载'), findsNothing);
      update.show('verifying');
      await tester.pump();
      expect(find.text('暂停下载'), findsNothing);
      expect(find.textContaining('KB/s'), findsNothing);
      update.show('staging');
      await tester.pump();
      expect(find.text('暂停下载'), findsNothing);
      expect(find.text('继续下载'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('$surface resumes without inheriting installation authority',
        (tester) async {
      final update = await _mount(tester, notice);
      Future<void> press(String label) async {
        final button = find.text(label);
        expect(button, findsOneWidget);
        await tester.ensureVisible(button);
        await tester.pump();
        await tester.tap(button);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      }

      await press('暂停下载');
      expect(find.textContaining('已暂停'), findsOneWidget);
      expect(find.textContaining('/s'), findsNothing);
      await press('继续下载');
      expect(update.calls, ['pause', 'resume']);
      await press('暂停下载');
      await press(notice ? '取消下载' : '取消');
      expect(update.calls, ['pause', 'resume', 'pause', 'cancel']);
      expect(find.text('继续下载'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
