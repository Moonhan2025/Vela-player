import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/config/versioned_file_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('v0.9.4 files and input', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vela_v094_services_');
    });

    tearDown(() => dir.delete(recursive: true));

    test('archives corrupt settings and leaves the legacy shape writable', () async {
      final file = File(p.join(dir.path, 'vela_settings.json'));
      final orphan = File('${file.path}.tmp');
      final corrupt = File('${file.path}.corrupt.bak');
      await file.writeAsBytes([0xff, 0xfe, 0x00]);
      await orphan.writeAsString('incomplete');
      await corrupt.writeAsString('old evidence');

      final store = AppSettingsStore(stateFilePath: file.path);
      await store.load();
      expect(store.playbackPreferences, PlaybackPreferences.defaults);
      expect(await orphan.exists(), isFalse);
      expect(await corrupt.readAsBytes(), [0xff, 0xfe, 0x00]);
      await store.setAutoNextEpisode(false);
      final json = jsonDecode(await file.readAsString()) as Map;
      expect(json['version'], 1);
      expect(json['playback'], containsPair('autoNextEpisode', false));
    });

    test('corrupt config is preserved when the preferred backup is blocked', () async {
      final file = File(p.join(dir.path, 'vela_appearance.json'));
      await file.writeAsString('{"schemaVersion":0}');
      await Directory('${file.path}.corrupt.bak').create();
      final store = AppearanceStore(file: file);
      addTearDown(store.dispose);
      await store.load();
      expect(store.preferences, AppearancePreferences.defaults);
      await store.setReduceMotion(true);
      final backups = await dir.list().where((entry) =>
          entry is File && entry.path.endsWith('.corrupt.bak')).toList();
      expect(backups, hasLength(1));
      expect(await (backups.single as File).readAsString(), '{"schemaVersion":0}');
    });

    test('cross-instance writers and reads share the temp-file queue', () async {
      VersionedFileStore store() => VersionedFileStore(
        directory: dir,
        fileName: 'shared.json',
        schemaVersion: 1,
      );
      final first = store();
      final second = store();
      final writes = <Future<void>>[];
      for (var i = 0; i < 12; i++) {
        writes.add((i.isEven ? first : second).write({'value': i}));
      }
      final read = first.read();
      writes.add(second.write({'value': 12}));
      expect(await read, {'value': 11});
      await Future.wait(writes);
      expect(await first.read(), {'value': 12});
      expect(await File(p.join(dir.path, 'shared.json.tmp')).exists(), isFalse);
    });

    test('a failed atomic write keeps the old file and allows retry', () async {
      final file = File(p.join(dir.path, 'locked.json'));
      final store = VersionedFileStore(
        file: file,
        fileName: 'locked.json',
        schemaVersion: 1,
      );
      await store.write({'value': 1});
      final blocker = await Directory('${file.path}.tmp').create();
      await expectLater(store.write({'value': 2}), throwsA(isA<FileSystemException>()));
      expect(await store.read(), {'value': 1});
      await blocker.delete();
      await store.write({'value': 3});
      expect(await store.read(), {'value': 3});
    });

    test('legacy appearance merges overlapping setters and keeps opaque black', () async {
      final file = File(p.join(dir.path, 'vela_appearance.json'));
      await file.writeAsString('{"accent":"sky_cyan"}');
      final store = AppearanceStore(directory: dir);
      addTearDown(store.dispose);
      await Future.wait([store.setOledPureBlack(true), store.setReduceMotion(true)]);
      expect(store.preferences.accent, VelaAccentPalette.skyCyan);
      expect(store.tokens.stageMaskArgb, 0xFF000000);
      final decoded = decodeVersionedJsonEnvelope(
        await file.readAsString(),
        currentSchemaVersion: 1,
      );
      expect(decoded.status, EnvelopeDecodeStatus.ok);
      expect(AppearancePreferences.fromJson(decoded.payload), store.preferences);
    });

    test('shortcut reload uses HID and Ctrl under IME and always protects Esc', () async {
      final keyboard = HardwareKeyboard();
      final store = ShortcutCoordinator(directory: dir, keyboard: keyboard);
      final reopened = ShortcutCoordinator(directory: dir, keyboard: keyboard);
      addTearDown(store.dispose);
      addTearDown(reopened.dispose);
      const usage = 0x00070007;
      final rebound = await store.rebind(
        action: ShortcutAction.takeScreenshot,
        isSecondary: false,
        chord: const ShortcutChord(usbHidUsage: usage, ctrl: true),
      );
      expect(rebound.accepted, isTrue);
      expect(rebound.clearedConflicts.single.action, ShortcutAction.openDanmakuSearch);
      final reserved = await store.rebind(
        action: ShortcutAction.takeScreenshot,
        isSecondary: false,
        chord: const ShortcutChord(usbHidUsage: kEscUsbHidUsage),
      );
      expect(reserved.accepted, isFalse);
      await store.setMouseWheelAction(MouseWheelAction.seek);
      await store.setMouseDoubleClickAction(MouseDoubleClickAction.none);
      await reopened.load();
      expect(reopened.config.mouseWheelAction, MouseWheelAction.seek);
      expect(reopened.config.mouseDoubleClickAction, MouseDoubleClickAction.none);

      keyboard.handleKeyEvent(const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.controlLeft,
        logicalKey: LogicalKeyboardKey.controlLeft,
        timeStamp: Duration.zero,
      ));
      const imeEvent = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyD,
        logicalKey: LogicalKeyboardKey.process,
        character: '中',
        timeStamp: Duration.zero,
      );
      expect(reopened.resolveKeyEvent(imeEvent), ShortcutAction.takeScreenshot);
      expect(reopened.resolveKeyEvent(imeEvent, filter: (_) => false), isNull);
      expect(reopened.resolveKeyEvent(const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyD,
        logicalKey: LogicalKeyboardKey.escape,
        timeStamp: Duration.zero,
      )), ShortcutAction.takeScreenshot);
      expect(reopened.resolveKeyEvent(const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.escape,
        logicalKey: LogicalKeyboardKey.keyD,
        timeStamp: Duration.zero,
      )), isNull);
      await reopened.resetAction(ShortcutAction.takeScreenshot);
      expect(reopened.resolveKeyEvent(imeEvent), isNull);
      await reopened.resetAll();
      expect(reopened.resolveKeyEvent(imeEvent), ShortcutAction.openDanmakuSearch);
      expect(reopened.config.mouseWheelAction, MouseWheelAction.volume);
    });

    const virtualKey = PhysicalKeyboardKey(0x00170049);
    for (final (logicalKey, physicalKey) in const [
      (LogicalKeyboardKey.keyI, PhysicalKeyboardKey.keyI),
      (LogicalKeyboardKey.keyZ, PhysicalKeyboardKey.keyZ),
      (LogicalKeyboardKey.f12, PhysicalKeyboardKey.f12),
    ]) {
      test('shortcut resolves virtual ${logicalKey.keyLabel} to its HID usage', () async {
        final store = ShortcutCoordinator(directory: dir, keyboard: HardwareKeyboard());
        addTearDown(store.dispose);
        final rebound = await store.rebind(
          action: ShortcutAction.takeScreenshot,
          isSecondary: false,
          chord: ShortcutChord(usbHidUsage: physicalKey.usbHidUsage),
        );
        expect(rebound.accepted, isTrue);
        for (final key in [virtualKey, const PhysicalKeyboardKey(0)]) {
          expect(store.resolveKeyEvent(KeyDownEvent(
            physicalKey: key,
            logicalKey: logicalKey,
            timeStamp: Duration.zero,
          )), ShortcutAction.takeScreenshot);
        }
      });
    }

    test('shortcut reserves virtual Esc and retains unmapped physical usages', () async {
      final store = ShortcutCoordinator(directory: dir, keyboard: HardwareKeyboard());
      addTearDown(store.dispose);
      final rebound = await store.rebind(
        action: ShortcutAction.takeScreenshot,
        isSecondary: false,
        chord: ShortcutChord(usbHidUsage: virtualKey.usbHidUsage),
      );
      expect(rebound.accepted, isTrue);
      expect(store.resolveKeyEvent(const KeyDownEvent(
        physicalKey: virtualKey,
        logicalKey: LogicalKeyboardKey.process,
        timeStamp: Duration.zero,
      )), ShortcutAction.takeScreenshot);
      expect(store.resolveKeyEvent(const KeyDownEvent(
        physicalKey: virtualKey,
        logicalKey: LogicalKeyboardKey.escape,
        timeStamp: Duration.zero,
      )), isNull);
    });
  });

  group('v0.9.4 playback services', () {
    late _ServiceBackend backend;
    late _ServiceQuality engine;
    late VelaPlayerController controller;

    setUp(() {
      backend = _ServiceBackend();
      engine = _ServiceQuality(backend.events);
      controller = _controller(backend, engine);
    });

    tearDown(() => controller.dispose());

    testWidgets('empty chapter-list is retried once and remains silent',
        (tester) async {
      backend.chapterList = '[]';
      await controller.openMediaItem(_item('one.mkv'), showToast: false);
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 500));
      expect(backend.chapterReads, 2);
      expect(controller.chaptersListenable.value, isEmpty);
      expect(controller.activeChapterListenable.value, isNull);
      expect(controller.skipSuggestionListenable.value, isNull);
      expect(controller.activeToast, isNull);
      await controller.closeCurrentMedia();
    });

    testWidgets('late chapters publish once and stale retries cannot cross episodes',
        (tester) async {
      await controller.openMediaItem(_item('one.mkv'), showToast: false);
      backend.chapterList = _chapterList;
      await tester.pump(const Duration(milliseconds: 150));
      expect(controller.chaptersListenable.value, hasLength(4));

      backend.chapterList = '[]';
      await controller.openMediaItem(_item('two.mkv'), showToast: false);
      backend.chapterList = _chapterList;
      await controller.closeCurrentMedia();
      await tester.pump(const Duration(milliseconds: 500));
      expect(backend.chapterReads, 3);
      expect(controller.chaptersListenable.value, isEmpty);
    });

    test('auto-skips each OP once and keeps stable chapter and suggestion values',
        () async {
      backend.chapterList = _chapterList;
      await controller.setAutoSkipOpEd(true);
      await controller.openMediaItem(_item('one.mkv'), showToast: false);
      backend.position(12);
      await pumpEventQueue(times: 2);
      expect(backend.seeks, [const Duration(seconds: 30)]);
      expect(controller.activeToast?.title, '已自动跳过片头');

      backend.position(12);
      final suggestion = controller.skipSuggestionListenable.value;
      var notifications = 0;
      controller.skipSuggestionListenable.addListener(() => notifications++);
      backend.position(13);
      backend.position(14);
      await pumpEventQueue(times: 2);
      expect(controller.skipSuggestionListenable.value, same(suggestion));
      expect(notifications, 0);
      expect(backend.seeks, [const Duration(seconds: 30)]);
      controller.dismissCurrentSkipSuggestion();
      backend.position(16);
      expect(controller.skipSuggestionListenable.value, isNull);

      await controller.nextChapter();
      await controller.previousChapter();
      await controller.jumpToChapter(3);
      expect(backend.seeks, containsAllInOrder([
        const Duration(seconds: 30),
        const Duration(seconds: 10),
        const Duration(seconds: 90),
      ]));
      await pumpEventQueue(times: 2);
      expect(backend.seeks.last, const Duration(seconds: 100));

      await controller.openMediaItem(_item('two.mkv'), showToast: false);
      backend.position(14);
      await pumpEventQueue(times: 2);
      expect(backend.seeks.last, const Duration(seconds: 30));
    });

    testWidgets('hold compare debounces both edges and restores on focus loss',
        (tester) async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), preferredSlot: 1);
      expect(engine.activeSlot, 1);
      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 149));
      expect(engine.activeSlot, 1);
      controller.handleHoldCompareKeyUp();
      await tester.pump(const Duration(milliseconds: 150));
      expect(engine.activeSlot, 1);

      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 150));
      expect(engine.activeSlot, 0);
      expect(controller.holdCompareListenable.value.isComparing, isTrue);
      controller.handleHoldCompareKeyUp();
      await tester.pump(const Duration(milliseconds: 149));
      expect(engine.activeSlot, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(engine.activeSlot, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 150));
      expect(engine.activeSlot, 0);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(engine.activeSlot, 1);
      expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await controller.closeCurrentMedia();
    });

    testWidgets('manual slot selection supersedes an in-flight comparison',
        (tester) async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), preferredSlot: 1);
      final inFlight = Completer<void>();
      engine.compareBarrier = inFlight.future;
      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 150));
      final selected = controller.switchQualitySlot(3);
      await tester.pump();
      inFlight.complete();
      await selected;
      controller.handleHoldCompareKeyUp();
      await tester.pump(const Duration(milliseconds: 150));
      expect(engine.activeSlot, 3);
      expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
      await controller.closeCurrentMedia();
    });

    testWidgets('in-flight S0 restores before the next episode opens',
        (tester) async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), preferredSlot: 1);
      final inFlight = Completer<void>();
      engine.compareBarrier = inFlight.future;
      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 150));
      final opening = controller.openMediaItem(_item('two.mkv'), showToast: false);
      inFlight.complete();
      await opening;
      expect(backend.events, containsAllInOrder(['slot:0', 'slot:1', 'open:two.mkv']));
      expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
      await controller.closeCurrentMedia();
    });

    test('one broken subtitle cannot block audio in a mixed drop', () async {
      backend.chapterList = _chapterList;
      backend.failSubtitle = true;
      await controller.handleDroppedPaths([
        'commentary.FLAC', 'broken.srt', 'episode.mkv',
      ]);
      expect(backend.events, containsAllInOrder([
        'open:episode.mkv', 'sub-add:broken.srt', 'audio-add:commentary.FLAC',
      ]));
      expect(backend.commands.last, ['audio-add', 'commentary.FLAC', 'select']);
      expect(controller.activeToast?.title, '已加载外挂音轨');
    });

    test('a drop during a switch waits and only dubs the new episode', () async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), preferredSlot: 1);
      final inFlight = Completer<void>();
      engine.compareBarrier = inFlight.future;
      final switching = controller.switchQualitySlot(0);
      final drop = controller.handleDroppedPaths(['two.mkv', 'commentary.flac']);
      try {
        await pumpEventQueue();
        expect(backend.events, isNot(contains('open:two.mkv')));
        expect(backend.commands, isEmpty);
      } finally {
        inFlight.complete();
        await switching;
      }
      await drop;
      expect(backend.events, containsAllInOrder([
        'open:two.mkv', 'audio-add:commentary.flac',
      ]));
    });

    testWidgets('backend stop cancels comparison and blocks new hold requests',
        (tester) async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), preferredSlot: 1);
      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 150));
      expect(engine.activeSlot, 0);
      await backend.stop();
      await tester.pump();
      expect(engine.activeSlot, 1);
      expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
      controller.handleHoldCompareKeyDown();
      await tester.pump(const Duration(milliseconds: 150));
      final slotAfterStop = engine.activeSlot;
      await controller.closeCurrentMedia();
      expect(slotAfterStop, 1);
    });

    test('delay writes clamp and the device audio delay survives the next open', () async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), showToast: false);
      await pumpEventQueue(times: 2);
      var shellUpdates = 0;
      controller.addListener(() => shellUpdates++);
      await Future.wait([
        controller.adjustSubDelay(0.10),
        controller.adjustSubDelay(0.10),
        controller.adjustAudioDelay(-12),
      ]);
      expect(controller.subDelaySecondsListenable.value, 0.20);
      expect(controller.audioDelaySecondsListenable.value, -10);
      expect(shellUpdates, 0);
      expect(controller.toastListenable.value?.title, contains('-10.00 s'));
      await controller.adjustSubDelay(48);
      expect(controller.subDelaySecondsListenable.value, 30);
      await controller.openMediaItem(_item('two.mkv'));
      expect(controller.subDelaySecondsListenable.value, 0);
      expect(controller.audioDelaySecondsListenable.value, -10.0);
      final audio = controller.audioCoordinator.preferencesNotifier.value;
      expect(audio.delayForDevice(audio.deviceName), -10.0);
      expect(backend.delaysAtOpen, [
        {'sub-delay': '0', 'audio-delay': '0.0'},
        {'sub-delay': '0', 'audio-delay': '-10.0'},
      ]);
    });

    test('frame, speed and track actions reuse the existing transport and lock', () async {
      backend.chapterList = _chapterList;
      await controller.openMediaItem(_item('one.mkv'), preferredSlot: 3);
      await controller.stepFrame(forward: true);
      await controller.stepFrame(forward: false);
      expect(backend.commands, [['frame-step'], ['frame-back-step']]);
      await controller.stepSpeed(faster: true);
      await controller.setHoldBoostRate(2.5);
      await controller.setRate(controller.playbackPreferencesNotifier.value.holdBoostRate);
      expect(backend.rates, [1, 1]);
      await controller.cycleQualitySlot();
      expect(engine.activeSlot, 0);
      await controller.stepSpeed(faster: true);
      await controller.resetSpeed();
      expect(backend.rates, [1, 1, 1.25, 1]);

      backend.update(backend.currentState.copyWith(tracks: const [
        TrackInfo(id: '1', type: TrackType.audio, isSelected: true),
        TrackInfo(id: '2', type: TrackType.audio),
        TrackInfo(id: '1', type: TrackType.subtitle, isSelected: true),
      ]));
      await controller.cycleAudioTrack();
      await controller.cycleSubtitleTrack();
      expect(backend.events, containsAllInOrder(['audio:2', 'subtitle:no']));
    });
  });

  test('native screenshots fall back, confirm a file, and keep unique names', () async {
    final dir = await Directory.systemTemp.createTemp('vela_v094_screenshot_');
    addTearDown(() => dir.delete(recursive: true));
    final primary = Directory(p.join(dir.path, 'unwritable'));
    await File(primary.path).writeAsString('placeholder');
    final fallback = Directory(p.join(dir.path, 'fallback'));
    final backend = _ServiceBackend()..chapterList = _chapterList;
    final controller = _controller(
      backend, _ServiceQuality(backend.events),
      screenshotDirectory: primary,
      screenshotFallbackDirectory: fallback,
    );
    addTearDown(controller.dispose);
    await controller.openMediaItem(_item('one.mkv'));
    final first = await controller.captureScreenshot();
    await controller.setScreenshotIncludeSubtitles(false);
    final second = await controller.captureScreenshot();
    expect(p.dirname(first!), fallback.path);
    expect(p.basename(first), matches(RegExp(r'^vela_\d{8}_\d{6}_\d{3}\.png$')));
    expect(second, isNot(first));
    expect(backend.commands, [
      ['screenshot-to-file', first, 'subtitles'],
      ['screenshot-to-file', second, 'video'],
    ]);
    expect(await File(second!).length(), greaterThan(0));
    expect(controller.activeToast?.title, '截图已保存');
  });

  test('new playback preferences and bottom safe margin round-trip', () async {
    final dir = await Directory.systemTemp.createTemp('vela_v094_prefs_');
    addTearDown(() => dir.delete(recursive: true));
    final bindingPath = p.join(dir.path, 'danmaku.json');
    final settingsPath = p.join(dir.path, 'settings.json');
    await File(settingsPath).writeAsString('{"version":1,"playback":{"autoNextEpisode":false}}');
    final backend = _ServiceBackend();
    final writer = _controller(
      backend, _ServiceQuality(backend.events),
      settingsStore: AppSettingsStore(stateFilePath: settingsPath),
      bindingStore: DiskDanmakuBindingStore(filePath: bindingPath),
    );
    addTearDown(writer.dispose);
    await Future.wait([
      writer.setHoldBoostRate(9),
      writer.setAutoSkipOpEd(true),
      writer.setScreenshotIncludeSubtitles(false),
    ]);
    await writer.updateDanmakuFilter((config) => config.copyWith(bottomSafeMarginPx: 88));

    final reloadBackend = _ServiceBackend();
    final reader = _controller(
      reloadBackend, _ServiceQuality(reloadBackend.events),
      settingsStore: AppSettingsStore(stateFilePath: settingsPath),
      bindingStore: DiskDanmakuBindingStore(filePath: bindingPath),
    );
    addTearDown(reader.dispose);
    await reader.loadPlaybackUiSettings();
    final preferences = reader.playbackPreferencesNotifier.value;
    expect(preferences.holdBoostRate, 4);
    expect(preferences.autoSkipOpEd, isTrue);
    expect(preferences.screenshotIncludeSubtitles, isFalse);
    expect(preferences.autoPlayNextEpisode, isFalse);
    expect(reader.danmakuFilterConfig.bottomSafeMarginPx, 88);
  });
}

const _chapterList = '''
[
  {"time":0,"title":"Cold open"},
  {"time":10,"title":"OP"},
  {"time":30,"title":"Part A"},
  {"time":90,"title":"Ending"}
]
''';

MediaItem _item(String locator) => MediaItem(
  id: locator,
  providerId: 'test',
  kind: MediaSourceKind.localFile,
  displayTitle: locator,
  locator: locator,
);

VelaPlayerController _controller(
  _ServiceBackend backend,
  _ServiceQuality engine, {
  AppSettingsStore? settingsStore,
  DiskDanmakuBindingStore? bindingStore,
  Directory? screenshotDirectory,
  Directory? screenshotFallbackDirectory,
}) => VelaPlayerController(
  runtimeConfig: const VelaRuntimeConfig(
    ajiRuntimeRoot: '',
    animejanaiConfPath: '',
    defaultHwdec: 'nvdec',
    defaultMediaDir: '',
    danmuApiEndpoint: '',
    danmuApiLauncherPath: '',
  ),
  playerBackend: backend,
  qualityEngine: engine,
  danmakuPipeline: VelaDanmakuPipeline(),
  mediaProvider: _ServiceMedia(),
  identityResolver: _ServiceMedia(),
  historyStore: LocalWatchHistoryStore(persistToDisk: false),
  settingsStore: settingsStore,
  danmakuBindingCache: bindingStore,
  screenshotDirectory: screenshotDirectory,
  screenshotFallbackDirectory: screenshotFallbackDirectory,
);

class _ServiceMedia implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'test';

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ServiceBackend implements PlayerBackend {
  final _states = StreamController<PlaybackState>.broadcast(sync: true);
  final events = <String>[];
  final commands = <List<String>>[];
  final seeks = <Duration>[];
  final rates = <double>[];
  final delaysAtOpen = <Map<String, String>>[];
  final _delays = <String, String>{};
  String? chapterList;
  int chapterReads = 0;
  bool failSubtitle = false;

  @override
  final NativeVideoSurfaceHost surfaceHost = _ServiceHost();

  @override
  PlaybackState currentState = const PlaybackState();

  @override
  Stream<PlaybackState> get stateStream => _states.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => const Stream.empty();

  @override
  Stream<BackendLogEntry> get logStream => const Stream.empty();

  void update(PlaybackState state) {
    currentState = state;
    _states.add(state);
  }

  void position(int seconds) =>
      update(currentState.copyWith(position: Duration(seconds: seconds)));

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    events.add('open:${request.uri}');
    delaysAtOpen.add(Map.of(_delays));
    update(PlaybackState(
      currentUri: request.uri,
      status: PlaybackStatus.playing,
      duration: const Duration(seconds: 100),
    ));
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seeks.add(position);
    update(currentState.copyWith(position: position));
  }

  @override
  Future<void> setRate(double rate) async {
    rates.add(rate);
  }

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    events.add('${type.name}:$trackId');
  }

  @override
  Future<void> stop() async => update(const PlaybackState(status: PlaybackStatus.idle));

  @override
  Future<void> setEngineProperty(String name, String value) async {
    if (name.endsWith('-delay')) _delays[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name != 'chapter-list') return null;
    chapterReads++;
    return chapterList;
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
    if (command.length > 1) events.add('${command.first}:${command[1]}');
    if (failSubtitle && command.first == 'sub-add') throw StateError('bad subtitle');
    if (command.first == 'screenshot-to-file') {
      await File(command[1]).writeAsBytes([1]);
    }
  }

  @override
  Future<void> dispose() => _states.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ServiceHost implements NativeVideoSurfaceHost {
  @override
  WindowStateSnapshot get currentWindowState => const WindowStateSnapshot();

  @override
  Stream<WindowStateSnapshot> get windowStateStream => const Stream.empty();

  @override
  Future<int?> acquireNativeHandle() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ServiceQuality implements QualityProfileEngine {
  _ServiceQuality(this.events);

  final List<String> events;
  Future<void>? compareBarrier;

  @override
  bool get isFilterFailed => false;

  @override
  int activeSlot = 0;

  @override
  Stream<int> get activeSlotStream => const Stream.empty();

  @override
  List<QualitySlotSpec> get availableSlots => const [
    QualitySlotSpec(
      slotIndex: 0,
      name: 'S0',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: 'S1',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
    QualitySlotSpec(
      slotIndex: 3,
      name: 'S3',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
  ];

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    if (slotIndex == 0) await compareBarrier;
    activeSlot = slotIndex;
    events.add('slot:$slotIndex');
    return QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);
  }

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async => null;

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
