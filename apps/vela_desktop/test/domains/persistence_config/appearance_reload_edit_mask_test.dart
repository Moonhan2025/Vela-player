import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart'
    show VelaPlayerController;
import 'package:vela_desktop/src/config/index.dart' show AppearanceStore;
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

const _preload = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.chromaticLight,
  qualityTier: VisualQualityTier.cinema,
);

const _rollback = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.oledBlack,
  qualityTier: VisualQualityTier.lite,
  followSystemBrightness: true,
  accent: VelaAccentPalette.skyCyan,
  navLayout: WorkspaceNavLayout.topBar,
);

void _seed(File file, AppearancePreferences prefs) {
  file.writeAsStringSync(
    encodeVersionedJsonEnvelope(
      schemaVersion: AppearancePreferences.currentSchemaVersion,
      payload: prefs.toJson(),
    ),
  );
}

void _expectDisk(File file, AppearancePreferences expected) {
  final saved = decodeVersionedJsonEnvelope(
    file.readAsStringSync(),
    currentSchemaVersion: AppearancePreferences.currentSchemaVersion,
  );
  expect(saved.status, EnvelopeDecodeStatus.ok);
  expect(saved.payload, expected.toJson());
}

// Keep the store futures on the widget clock. Yield for real file events
// until the specific read queued behind the writes has completed.
Future<void> _finishIo(WidgetTester tester, Future<void> read) async {
  var done = false;
  final observed = read.then<void>((_) {
    done = true;
  });
  for (var i = 0; i < 200 && !done; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  expect(done, isTrue, reason: 'Appearance read did not finish');
  await observed;
}

Future<VelaPlayerController> _open(
  WidgetTester tester,
  AppearanceStore store,
) async {
  await _finishIo(tester, store.load());
  expect(store.preferences, _preload);
  final controller = createControlCenterTestController();
  final status = ValueNotifier(testEnhancementStatus());
  addTearDown(controller.dispose);
  addTearDown(status.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ControlCenterOverlay(
          controller: controller,
          enhancementStatus: status,
          initialSection: ControlCenterSection.appearance,
          appearanceStore: store,
          onClose: () {},
          onImportRuntime: () async {},
          onRemoveRuntime: () async {},
          onSetEnhancementEnabled: (_) async {},
          onSelectEnhancementPreset: (_) async {},
          onRefreshPreflight: () async {},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget);
  await tester.tap(target);
  await tester.pump();
}

void main() {
  late File file;
  late AppearanceStore store;

  setUp(() {
    final dir = Directory.systemTemp.createTempSync('vela-appearance-edit-');
    addTearDown(() => dir.deleteSync(recursive: true));
    file = File('${dir.path}/vela_appearance.json');
    _seed(file, _preload);
    store = AppearanceStore(file: file);
    addTearDown(store.dispose);
  });

  AppearanceStore reopen() {
    final fresh = AppearanceStore(file: file);
    addTearDown(fresh.dispose);
    return fresh;
  }

  // Use the public control center and pre-existing store API throughout so
  // the re-selection regression also compiles against the original store.
  final light = _rollback.copyWith(surfaceTheme: _preload.surfaceTheme);
  final balanced = _rollback.copyWith(qualityTier: VisualQualityTier.balanced);
  final dark = _rollback.copyWith(surfaceTheme: VelaSurfaceTheme.chromaticDark);
  for (final (labels, restored, edits) in [
    (['浅色'], _rollback, [light]),
    (['均衡'], _rollback, [balanced]),
    (['影院'], _rollback, [_rollback.copyWith(qualityTier: _preload.qualityTier)]),
    (['跟随系统'], _rollback.copyWith(followSystemBrightness: false), [_rollback]),
    (
      ['深色', '均衡', '浅色'],
      _rollback,
      [
        dark,
        dark.copyWith(qualityTier: VisualQualityTier.balanced),
        balanced.copyWith(surfaceTheme: _preload.surfaceTheme),
      ],
    ),
  ]) {
    final selection = labels.join(' → ');
    testWidgets('ControlCenterOverlay preserves explicit $selection across rollback', (
      tester,
    ) async {
      final controller = await _open(tester, store);
      final gate = Completer<bool>();
      store.startupRecovery = gate.future;
      _seed(file, restored);
      for (final label in labels) {
        if (label == '浅色' || label == '影院') {
          final chip = find.widgetWithText(ChoiceChip, label);
          expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
        }
        await _tap(tester, label);
      }
      // The click has already reached the store before startup requests
      // its reload. Waiting for the read before clicking hides the bug.
      expect(store.preferences, _preload);
      _expectDisk(file, restored);
      await _finishIo(tester, store.reload());
      expect(store.preferences, restored);
      final seen = <AppearancePreferences>[];
      store.preferencesListenable.addListener(() => seen.add(store.preferences));
      gate.complete(true);
      await tester.pump();

      final fresh = reopen();
      await _finishIo(tester, fresh.load());
      _expectDisk(file, edits.last);
      expect(fresh.preferences, edits.last);
      expect(store.preferences, edits.last);
      expect(seen, edits);
      expect(controller.activeToast, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final gated in [false, true]) {
    test('edits submitted during reload preserve call order (gated=$gated)', () async {
      await store.load();
      _seed(file, _rollback);
      final gate = Completer<bool>();
      if (gated) store.startupRecovery = gate.future;
      final reading = store.reload();
      final writes = [
        store.setAccent(VelaAccentPalette.amberGold),
        store.setReduceMotion(true),
        store.setAccent(_preload.accent),
      ];
      await reading;
      gate.complete(true);
      await Future.wait(writes);
      final expected = _rollback.copyWith(accent: _preload.accent, reduceMotion: true);
      expect(store.preferences, expected);
      _expectDisk(file, expected);
      final fresh = reopen();
      await fresh.load();
      expect(fresh.preferences, expected);
    });
  }

  for (final replace in [false, true]) {
    test('discard edit when recovery is ${replace ? 'replaced' : 'denied'}', () async {
      await store.load();
      final gate = Completer<bool>();
      store.startupRecovery = gate.future;
      final edit = store.setReduceMotion(true);
      _seed(file, _rollback);
      await store.reload();
      if (replace) store.startupRecovery = Future<bool>.value(true);
      gate.complete(replace);
      await edit;
      expect(store.preferences, _rollback);
      _expectDisk(file, _rollback);
    });
  }

  test('cancelled reload discards all waiting edits', () async {
    await store.load();
    _seed(file, _rollback);
    await Future.wait([
      store.reload(current: () => false),
      store.setAccent(_preload.accent),
      store.setReduceMotion(true),
    ]);
    expect(store.preferences, _preload);
    _expectDisk(file, _rollback);
  });

  test('edits after rollback cannot cross another reload on the same gate', () async {
    await store.load();
    final gate = Completer<bool>();
    store.startupRecovery = gate.future;
    _seed(file, _rollback);
    await store.reload();
    expect(store.preferences, _rollback);

    // Recovery is still upgrading the database when the user clicks.
    final edit = store.setReduceMotion(true);
    final latest = _preload.copyWith(accent: VelaAccentPalette.amberGold);
    _seed(file, latest);
    final bytes = file.readAsBytesSync();
    await store.reload();
    gate.complete(true);
    await edit;

    expect(store.preferences, latest);
    expect(file.readAsBytesSync(), bytes);
    _expectDisk(file, latest);
    final fresh = reopen();
    await fresh.load();
    expect(fresh.preferences, latest);
  });

  for (final cancelled in [false, true]) {
    test('new gate allows its first rollback (previous cancelled=$cancelled)', () async {
      await store.load();
      store.startupRecovery = Future<bool>.value(!cancelled);
      await store.reload(current: () => !cancelled);
      final gate = Completer<bool>();
      store.startupRecovery = gate.future;
      final edit = store.setReduceMotion(true);
      _seed(file, _rollback);
      await store.reload();
      gate.complete(true);
      await edit;
      final expected = _rollback.copyWith(reduceMotion: true);
      expect(store.preferences, expected);
      _expectDisk(file, expected);
    });
  }

  test('edit during ordinary preload survives the first rollback on a new gate', () async {
    await store.load();
    final gateA = Completer<bool>();
    store.startupRecovery = gateA.future;
    await store.reload(current: () => false);
    gateA.complete(false);

    final gateB = Completer<bool>();
    store.startupRecovery = gateB.future;
    final preload = store.load();
    final edit = store.setReduceMotion(true);
    await preload;
    expect(store.preferences, _preload);

    _seed(file, _rollback);
    await store.reload();
    expect(store.preferences, _rollback);
    gateB.complete(true);
    await edit;

    final expected = _rollback.copyWith(reduceMotion: true);
    expect(store.preferences, expected);
    _expectDisk(file, expected);
    final fresh = reopen();
    await fresh.load();
    expect(fresh.preferences, expected);
  });

  for (final cancelled in [false, true]) {
    test('gate changes during the old rollback read (cancelled=$cancelled)', () async {
      await store.load();
      final gateA = Completer<bool>();
      store.startupRecovery = gateA.future;
      final oldRead = store.reload(current: () => !cancelled);

      // Submit under B before A's read can finish or report cancellation.
      final gateB = Completer<bool>();
      store.startupRecovery = gateB.future;
      final edit = store.setReduceMotion(true);
      await oldRead;
      gateA.complete(false);

      _seed(file, _rollback);
      await store.reload();
      expect(store.preferences, _rollback);
      gateB.complete(true);
      await edit;

      final expected = _rollback.copyWith(reduceMotion: true);
      expect(store.preferences, expected);
      _expectDisk(file, expected);
      final fresh = reopen();
      await fresh.load();
      expect(fresh.preferences, expected);
    });
  }

  for (final replaceGate in [false, true]) {
    test('first edit after cancellation re-reads disk (new gate=$replaceGate)', () async {
      await store.load();
      if (replaceGate) store.startupRecovery = Future<bool>.value(false);
      _seed(file, _rollback);
      await store.reload(current: () => false);
      expect(store.preferences, _preload);
      if (replaceGate) store.startupRecovery = Future<bool>.value(true);
      await store.setReduceMotion(true);

      final expected = _rollback.copyWith(reduceMotion: true);
      expect(store.preferences, expected);
      _expectDisk(file, expected);
      final fresh = reopen();
      await fresh.load();
      expect(fresh.preferences, expected);
    });
  }

  test('cancellation retires gated edits without dropping the next edit', () async {
    await store.load();
    final gate = Completer<bool>();
    store.startupRecovery = gate.future;
    final stale = store.setReduceMotion(true);
    _seed(file, _rollback);
    await store.reload(current: () => false);
    final valid = store.setAccent(VelaAccentPalette.amberGold);
    gate.complete(true);
    await Future.wait([stale, valid]);
    final expected = _rollback.copyWith(accent: VelaAccentPalette.amberGold);
    expect(store.preferences, expected);
    _expectDisk(file, expected);
  });

  for (final gated in [false, true]) {
    test('superseding reload invalidates an earlier edit (gated=$gated)', () async {
      await store.load();
      _seed(file, _rollback);
      final gate = Completer<bool>();
      if (gated) store.startupRecovery = gate.future;
      final first = store.reload();
      final edit = store.setReduceMotion(true);
      await Future.wait([first, store.reload()]);
      gate.complete(true);
      await edit;
      expect(store.preferences, _rollback);
      _expectDisk(file, _rollback);
    });
  }

  test('disposing during recovery and reload discards pending edits', () async {
    final pending = AppearanceStore(file: file);
    await pending.load();
    _seed(file, _rollback);
    final gate = Completer<bool>();
    pending.startupRecovery = gate.future;
    final reading = pending.reload();
    final edit = pending.setReduceMotion(true);
    pending.dispose();
    gate.complete(true);
    await Future.wait([reading, edit]);
    _expectDisk(file, _rollback);
  });

  test('failed writes restore the last saved preview and allow retry', () async {
    await store.load();
    final blocker = await Directory('${file.path}.tmp').create();
    await Future.wait([
      expectLater(store.setReduceMotion(true), throwsA(isA<FileSystemException>())),
      expectLater(store.setOledPureBlack(true), throwsA(isA<FileSystemException>())),
    ]);
    expect(store.preferences, _preload);
    _expectDisk(file, _preload);
    await blocker.delete();
    await store.setAccent(VelaAccentPalette.skyCyan);
    _expectDisk(file, _preload.copyWith(accent: VelaAccentPalette.skyCyan));
  });

  for (final failFirst in [true, false]) {
    final order = failFirst ? 'failure then success' : 'success then failure';
    test('overlapping writes keep the last successful accent ($order)', () async {
      await store.load();
      final outer = Zone.current;
      final blocker = Directory('${file.path}.blocked')..createSync();
      final blockedFile = File(blocker.path);

      // Redirect only the failing edit's temporary file. Both writes use
      // the real path queue without racing a filesystem change between them.
      Future<void> failingEdit(VelaAccentPalette accent) => IOOverrides.runZoned(
        () => store.setAccent(accent),
        createFile: (path) => path == '${file.path}.tmp'
            ? blockedFile
            : outer.run(() => File(path)),
      );

      const first = VelaAccentPalette.amberGold;
      const second = VelaAccentPalette.skyCyan;
      final a = failFirst ? failingEdit(first) : store.setAccent(first);
      final b = failFirst ? store.setAccent(second) : failingEdit(second);
      await Future.wait([
        expectLater(failFirst ? a : b, throwsA(isA<FileSystemException>())),
        failFirst ? b : a,
      ]);

      final expected = _preload.copyWith(accent: failFirst ? second : first);
      expect(store.preferences, expected);
      _expectDisk(file, expected);
      final fresh = reopen();
      await fresh.load();
      expect(fresh.preferences, expected);
    });
  }

  testWidgets('unmount before recovery releases an edit leaves disk intact', (tester) async {
    final controller = await _open(tester, store);
    final gate = Completer<bool>();
    store.startupRecovery = gate.future;
    await _tap(tester, '均衡');
    await tester.pumpWidget(const SizedBox.shrink());
    _seed(file, _rollback);
    await _finishIo(tester, store.reload());
    gate.complete(true);
    await tester.pump();
    final fresh = reopen();
    await _finishIo(tester, fresh.load());
    expect(fresh.preferences, _rollback);
    expect(store.preferences, _rollback);
    _expectDisk(file, _rollback);
    expect(controller.activeToast, isNull);
    expect(tester.takeException(), isNull);
  });

  for (final mounted in [true, false]) {
    testWidgets('save failure reports a toast only while mounted=$mounted', (tester) async {
      final controller = await _open(tester, store);
      Directory('${file.path}.tmp').createSync();
      await _tap(tester, '均衡');
      // The write has started, but real I/O has not been pumped yet.
      expect(store.preferences.qualityTier, VisualQualityTier.balanced);
      expect(controller.activeToast, isNull);
      if (!mounted) await tester.pumpWidget(const SizedBox.shrink());
      final fresh = reopen();
      await _finishIo(tester, fresh.load());
      expect(controller.activeToast?.title, mounted ? '外观设置未能保存到磁盘' : null);
      expect(store.preferences, _preload);
      expect(fresh.preferences, _preload);
      _expectDisk(file, _preload);
      expect(tester.takeException(), isNull);
      if (mounted) await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
