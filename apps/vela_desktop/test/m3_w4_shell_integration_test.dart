import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/danmaku_inline_action_bar.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/shell/shell_shortcut_dispatcher.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

final class _W4Backend extends ControlCenterFakePlayerBackend
    implements DisplayHdrStateProvider, SubtitleAvoidanceControl {
  final Map<String, String> properties = <String, String>{
    'sub-margin-y': '30',
    'sub-margin-y-offset': '0',
    'option-info/sub-margin-y-offset/type': 'int',
    'sid': '1',
    'sub-text': 'Plain dialogue',
  };
  final StreamController<PlaybackState> _states =
      StreamController<PlaybackState>.broadcast(sync: true);
  final StreamController<DisplayHdrState> _hdrStates =
      StreamController<DisplayHdrState>.broadcast(sync: true);
  final List<(String, String)> writes = <(String, String)>[];
  final List<TrackInfo> tracks = const <TrackInfo>[
    TrackInfo(
      id: '1',
      type: TrackType.subtitle,
      codec: 'subrip',
      isSelected: true,
    ),
  ];
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  DisplayHdrState _hdrState = DisplayHdrState.sdr;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _states.stream;

  @override
  DisplayHdrState get displayHdrState => _hdrState;

  @override
  Stream<DisplayHdrState> get displayHdrStateStream => _hdrStates.stream;

  void emitHdr(DisplayHdrState state) {
    _hdrState = state;
    if (!_hdrStates.isClosed) _hdrStates.add(state);
  }

  void emitState(PlaybackState state) {
    _state = state;
    if (!_states.isClosed) _states.add(state);
  }

  PlaybackState playingAt(Duration position) => PlaybackState(
    status: PlaybackStatus.playing,
    currentUri: _state.currentUri,
    position: position,
    duration: const Duration(minutes: 24),
    tracks: tracks,
  );

  PlaybackState pausedAt(Duration position) => PlaybackState(
    status: PlaybackStatus.paused,
    currentUri: _state.currentUri,
    position: position,
    duration: const Duration(minutes: 24),
    tracks: tracks,
  );

  @override
  Future<void> open(MediaOpenRequest request) async {
    emitState(
      PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: request.uri,
        position: const Duration(seconds: 1),
        duration: const Duration(minutes: 24),
        tracks: tracks,
      ),
    );
  }

  @override
  Future<void> stop() async {
    emitState(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> togglePlayPause() async {
    emitState(
      _state.copyWith(
        status: _state.isPlaying
            ? PlaybackStatus.paused
            : PlaybackStatus.playing,
      ),
    );
  }

  @override
  Future<void> play() async {
    if (!_state.isPlaying) {
      emitState(_state.copyWith(status: PlaybackStatus.playing));
    }
  }

  @override
  Future<void> pause() async {
    if (_state.isPlaying) {
      emitState(_state.copyWith(status: PlaybackStatus.paused));
    }
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<bool> supportsSubtitleMarginOffset() async =>
      properties['option-info/sub-margin-y-offset/type'] == 'int';

  @override
  Future<int?> readSubtitleMarginY({required bool secondary}) async =>
      int.tryParse(
        properties[secondary ? 'secondary-sub-margin-y' : 'sub-margin-y'] ?? '',
      );

  @override
  Future<void> writeSubtitleMarginY({
    required bool secondary,
    required int value,
  }) async {
    final key = secondary ? 'secondary-sub-margin-y' : 'sub-margin-y';
    properties[key] = '$value';
    writes.add((key, '$value'));
  }

  @override
  Future<int?> readSubtitleMarginYOffset({required bool secondary}) async =>
      int.tryParse(
        properties[secondary
                ? 'secondary-sub-margin-y-offset'
                : 'sub-margin-y-offset'] ??
            '',
      );

  @override
  Future<void> writeSubtitleMarginYOffset({
    required bool secondary,
    required int value,
  }) async {
    final key = secondary
        ? 'secondary-sub-margin-y-offset'
        : 'sub-margin-y-offset';
    properties[key] = '$value';
    writes.add((key, '$value'));
  }

  @override
  Future<String?> readActiveSubtitleText({required bool secondary}) async =>
      properties[secondary ? 'secondary-sub-text' : 'sub-text'];

  @override
  Future<void> dispose() async {
    await _states.close();
    await _hdrStates.close();
    await super.dispose();
  }
}

final class _ShellHarness {
  _ShellHarness({
    required this.tempDir,
    required this.settings,
    required this.appearance,
    required this.shortcuts,
    required this.backend,
    required this.pipeline,
    required this.ruleStore,
    required this.controller,
  });

  final Directory tempDir;
  final AppSettingsStore settings;
  final AppearanceStore appearance;
  final ShortcutCoordinator shortcuts;
  final _W4Backend backend;
  final VelaDanmakuPipeline pipeline;
  final DanmakuBlockRuleStore ruleStore;
  final VelaPlayerController controller;

  static Future<_ShellHarness> create() async {
    final tempDir = Directory.systemTemp.createTempSync('vela_m3_w4_');
    final settings = AppSettingsStore(
      stateFilePath: p.join(tempDir.path, 'vela_settings.json'),
      persistToDisk: false,
    );
    final appearance = AppearanceStore(directory: tempDir);
    final shortcuts = ShortcutCoordinator(directory: tempDir);
    final backend = _W4Backend();
    final ruleStore = DanmakuBlockRuleStore(persistToDisk: false);
    final pipeline = VelaDanmakuPipeline(
      blockRuleStore: ruleStore,
      runtimeSettings: settings,
      userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
    );
    final media = ControlCenterFakeMediaProvider();
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      settingsStore: settings,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: pipeline,
      danmakuBlockRuleStore: ruleStore,
      mediaProvider: media,
      identityResolver: media,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path}),
      enableLocalFontProbe: false,
    );
    return _ShellHarness(
      tempDir: tempDir,
      settings: settings,
      appearance: appearance,
      shortcuts: shortcuts,
      backend: backend,
      pipeline: pipeline,
      ruleStore: ruleStore,
      controller: controller,
    );
  }

  Widget buildShell({
    VelaProfileBackupService? profileBackupService,
    Future<String?> Function()? profileExportPicker,
  }) => MaterialApp(
    home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
      child: VelaShellPage(
        controller: controller,
        startupArgs: const <String>['skip'],
        appearanceStore: appearance,
        shortcutCoordinator: shortcuts,
        profileBackupService: profileBackupService,
        profileExportPicker: profileExportPicker,
      ),
    ),
  );

  Future<void> pumpShell(
    WidgetTester tester, {
    VelaProfileBackupService? profileBackupService,
    Future<String?> Function()? profileExportPicker,
  }) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await appearance.load();
      await shortcuts.load();
    });
    await tester.pumpWidget(
      buildShell(
        profileBackupService: profileBackupService,
        profileExportPicker: profileExportPicker,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
  }

  Future<void> openEpisode(
    WidgetTester tester, {
    required List<DanmakuComment> comments,
    String locator = 'w4-episode.mkv',
    String id = 'w4-ep-1',
  }) async {
    const identity = MediaEpisodeIdentity(
      episodeKey: 'w4-ep-1',
      series: MediaIdentity(canonicalId: 'w4-series', title: 'W4 Series'),
      episodeIndex: 1,
      episodeNumber: 1,
    );
    await tester.runAsync(() async {
      await controller.openMediaItem(
        MediaItem(
          id: id,
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'W4 Episode',
          locator: locator,
          episodeIdentity: identity,
        ),
        showToast: false,
      );
    });
    await tester.pump(const Duration(milliseconds: 30));
    for (var i = 0; i < 40 && pipeline.lastRestoreDecision == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    await tester.runAsync(() async {
      await pipeline.applyRemoteComments(
        episodeKey: identity.episodeKey,
        comments: comments,
        label: 'W4 Source',
        serverUrl: 'http://127.0.0.1:9321/87654321',
        serverLabel: 'danmu_api',
        sourceId: 'danmu_api',
      );
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
  }

  Future<void> dispose() async {
    controller.dispose();
    await pipeline.dispose();
    ruleStore.dispose();
    appearance.dispose();
    shortcuts.dispose();
    settings.dispose();
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } on FileSystemException {
      // Best-effort temp cleanup.
    }
  }
}

DanmakuComment _comment(
  String id,
  String text, {
  int timeMs = 1000,
  DanmakuMode mode = DanmakuMode.topFixed,
}) => DanmakuComment(
  id: id,
  sourceId: 'danmu_api',
  timestamp: Duration(milliseconds: timeMs),
  text: text,
  mode: mode,
  colorArgb: 0xFFFFFFFF,
);

DanmakuCanvasOverlayDebugHandle _overlayDebug(WidgetTester tester) =>
    tester.state(find.byType(DanmakuCanvasOverlay))
        as DanmakuCanvasOverlayDebugHandle;

Offset? _findDanmakuHit(WidgetTester tester) {
  final handle = _overlayDebug(tester);
  for (double y = 60; y < 600; y += 6) {
    for (double x = 80; x < 1200; x += 40) {
      if (handle.debugHitTest(Offset(x, y)) != null) return Offset(x, y);
    }
  }
  return null;
}

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  for (var i = 0; i < 60; i++) {
    if (condition()) {
      await tester.pump();
      return;
    }
    await tester.pump(const Duration(milliseconds: 4));
  }
}

void main() {
  test('vela_player_controller.dart physical lines <= 1194', () {
    final lines = File(
      'lib/src/app/vela_player_controller.dart',
    ).readAsLinesSync().length;
    expect(lines, lessThanOrEqualTo(1194));
  });

  test(
    'S-01 Esc ladder keeps command palette first, then closes inline danmaku bar one layer at a time',
    () async {
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        settingsStore: AppSettingsStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);
      final shortcuts = ShortcutCoordinator();
      addTearDown(shortcuts.dispose);
      final stats = ValueNotifier<MediaStatsOverlayMode>(
        MediaStatsOverlayMode.temporary,
      );
      addTearDown(stats.dispose);

      var palette = true;
      var inlineSelection = true;
      var popover = true;
      var queue = true;

      final dispatcher = ShellShortcutDispatcher(
        readController: () => controller,
        readShortcuts: () => shortcuts,
        isTextInputFocused: () => false,
        isDanmakuFocused: () => false,
        isCommandPaletteOpen: () => palette,
        isControlCenterOpen: () => false,
        isSeriesDrawerOpen: () => false,
        isQueueDrawerOpen: () => queue,
        isSearchDialogOpen: () => false,
        isOsdPopoverOpen: () => popover,
        isInlineDanmakuSelectionOpen: () => inlineSelection,
        onCloseInlineDanmakuSelection: () => inlineSelection = false,
        statsOverlayMode: stats,
        statsOverlayKey: GlobalKey<MediaStatsOverlayState>(),
        onCloseCommandPalette: () => palette = false,
        onToggleCommandPalette: () {},
        onCloseControlCenter: () {},
        onToggleDiagnosticsCenter: () {},
        onCloseOsdPopover: () => popover = false,
        onCloseEpisodeQueue: () => queue = false,
        onDismissTextInput: () {},
        onHideTextInputInControlCenter: () {},
        onBumpOsdVisibility: () {},
        onSpeedBoostChanged: () {},
      );
      addTearDown(dispatcher.dispose);
      final node = FocusNode();
      addTearDown(node.dispose);
      const esc = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.escape,
        logicalKey: LogicalKeyboardKey.escape,
        timeStamp: Duration.zero,
      );

      // Command palette always wins and leaves the selection bar for the next Esc.
      dispatcher.handleKeyEvent(node, esc);
      expect(palette, isFalse);
      expect(inlineSelection, isTrue);
      expect(popover, isTrue);

      // Next Esc closes only the inline action bar.
      dispatcher.handleKeyEvent(node, esc);
      expect(inlineSelection, isFalse);
      expect(popover, isTrue);
      expect(queue, isTrue);
      expect(stats.value, MediaStatsOverlayMode.temporary);

      // Existing ladder continues one rung at a time.
      dispatcher.handleKeyEvent(node, esc);
      expect(popover, isFalse);
      expect(queue, isTrue);
      dispatcher.handleKeyEvent(node, esc);
      expect(queue, isFalse);
      expect(stats.value, MediaStatsOverlayMode.temporary);
      dispatcher.handleKeyEvent(node, esc);
      expect(stats.value, MediaStatsOverlayMode.hidden);
    },
  );

  test('outbound proxy persists in a dedicated local config file, never in settings or profile', () async {
    final tempDir = await Directory.systemTemp.createTemp('vela_w4_proxy_');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final settingsPath = p.join(tempDir.path, 'vela_settings.json');
    final store = AppSettingsStore(stateFilePath: settingsPath);
    addTearDown(store.dispose);
    const config = DanmakuOutboundProxyConfig(
      mode: DanmakuOutboundProxyMode.custom,
      customProxyUrl: 'http://127.0.0.1:7890',
    );
    await store.setDanmakuOutboundProxy(config);
    await store.setAutoNextEpisode(false);
    expect(
      store.danmakuOutboundProxy.effectiveFingerprint,
      'custom:http://127.0.0.1:7890',
    );
    final proxyFile = File(p.join(tempDir.path, 'vela_danmaku_proxy.json'));
    expect(await proxyFile.exists(), isTrue);
    expect(await proxyFile.readAsString(), contains('7890'));
    final settingsText = await File(settingsPath).readAsString();
    expect(settingsText, isNot(contains('7890')));
    expect(settingsText, isNot(contains('customProxyUrl')));

    final reloaded = AppSettingsStore(stateFilePath: settingsPath);
    addTearDown(reloaded.dispose);
    await reloaded.load();
    expect(
      reloaded.danmakuOutboundProxy.effectiveFingerprint,
      'custom:http://127.0.0.1:7890',
    );

    await expectLater(
      () => store.setDanmakuOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: 'http://user:pass@127.0.0.1:7890',
        ),
      ),
      throwsArgumentError,
    );
  });

  test(
    'DesktopLibrary startup recovery service binds workspace preferences and danmaku source states',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('vela_w4_lib_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path});
      await Directory(dataDir.rootPath).create(recursive: true);
      final timing = StartupTimingRecorder()..startMain();
      timing.markAppFirstFrame();
      final library = DesktopLibrary(
        dataDir,
        recorder: timing,
        endOfFrame: () async {},
      );
      addTearDown(library.close);
      await library.ready();
      expect(library.backup, isNotNull);
      expect(library.backup!.readWorkspacePreferences, isNotNull);
      expect(library.backup!.readDanmakuSourceStates, isNotNull);
      expect(library.backup!.onWorkspacePreferencesApplied, isNotNull);
      expect(library.backup!.onDanmakuSourceStatesApplied, isNotNull);

      const workspace = ProfileWorkspacePreferences(
        libraryFilter: 'local',
        librarySort: 'title',
        libraryViewMode: 'list',
      );
      await library.saveWorkspacePreferences(workspace);
      expect(library.workspacePreferences, workspace);
      const states = <DanmakuSourceStateEntry>[
        DanmakuSourceStateEntry(sourceKey: 'bilibili', enabled: false),
      ];
      await library.bindings.saveDanmakuSourceStates(states);
      final profile = await library.backup!.buildProfile();
      expect(profile.workspacePreferences, workspace);
      expect(profile.danmakuSourceStates, equals(states));

      final imported = File(dataDir.child('reload.vela-profile'));
      await imported.writeAsString(const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        danmakuPreferences: {'opacity': 0.72},
        danmakuSourceStates: [
          DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: false),
        ],
      ).encodePrettyJson());
      expect((await library.backup!.importFromFile(imported)).success, isTrue);
      expect(library.bindings.danmakuSourceStates, hasLength(2));
      await library.bindings.reload();
      expect(library.bindings.danmakuPreferences?['opacity'], 0.72);
      expect(library.bindings.danmakuSourceStates, hasLength(2));
    },
  );

  testWidgets(
    'shell wires inline hit-test, Alt/AltGr/blur, targeted undo toast, HDR stream bridge, and Esc',
    (tester) async {
      final harness = await _ShellHarness.create();
      addTearDown(harness.dispose);
      await harness.pumpShell(tester);
      await harness.openEpisode(
        tester,
        comments: <DanmakuComment>[
          _comment('c1', '前方高能 ×5'),
        ],
      );
      harness.backend.emitState(
        harness.backend.pausedAt(const Duration(seconds: 1)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      final overlay = tester.widget<DanmakuCanvasOverlay>(
        find.byType(DanmakuCanvasOverlay),
      );
      expect(overlay.selectionController, isNotNull);
      expect(overlay.isPausedListenable, isNotNull);
      expect(overlay.isAltModifierListenable, isNotNull);
      expect(overlay.displayHdrState, DisplayHdrState.sdr);

      final target = _findDanmakuHit(tester);
      expect(target, isNotNull);
      await tester.tapAt(target!);
      await tester.pump();
      expect(find.byType(DanmakuInlineActionBar), findsOneWidget);

      // S-01 Esc closes only the inline action bar.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(DanmakuInlineActionBar), findsNothing);

      // Block keyword via action bar publishes an undo toast with a rule id,
      // and undo removes only that exact rule.
      await tester.tapAt(target);
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-inline-block-keyword')),
      );
      await _waitFor(
        tester,
        () =>
            harness.ruleStore.current.rules.isNotEmpty &&
            harness.controller.activeToast?.actionLabel == '撤销',
      );
      final firstRule = harness.ruleStore.current.rules.single;
      expect(firstRule.pattern, '前方高能');
      expect(firstRule.kind, DanmakuBlockRuleKind.keyword);
      final later = await harness.ruleStore.addRuleWithId(pattern: '后来规则');
      expect(later.ruleId, isNotNull);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('撤销'));
      await _waitFor(
        tester,
        () => harness.ruleStore.current.rules.every(
          (rule) => rule.id != firstRule.id,
        ),
      );
      expect(
        harness.ruleStore.current.rules.map((rule) => rule.id),
        contains(later.ruleId),
      );

      // Similar block rule action also works and returns a rule id.
      await tester.runAsync(() async {
        await harness.pipeline.applyRemoteComments(
          episodeKey: 'w4-ep-1',
          comments: <DanmakuComment>[
            _comment('c2', '相似屏蔽测试文本'),
          ],
          label: 'W4 Source',
          serverUrl: 'http://127.0.0.1:9321/87654321',
          serverLabel: 'danmu_api',
          sourceId: 'danmu_api',
        );
      });
      await tester.pump();
      final secondTarget = _findDanmakuHit(tester);
      expect(secondTarget, isNotNull);
      await tester.tapAt(secondTarget!);
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-inline-block-similar')),
      );
      await _waitFor(
        tester,
        () => harness.ruleStore.current.rules.any(
          (rule) => rule.kind == DanmakuBlockRuleKind.similar,
        ),
      );
      final similarRule = harness.ruleStore.current.rules.firstWhere(
        (rule) => rule.kind == DanmakuBlockRuleKind.similar,
      );
      expect(similarRule.pattern, '相似屏蔽测试文本');
      await harness.ruleStore.removeRule(similarRule.id);

      // Alt/AltGr/blur states on the real shell.
      harness.backend.emitState(
        harness.backend.playingAt(const Duration(seconds: 1)),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      expect(
        tester
            .widget<DanmakuCanvasOverlay>(
              find.byType(DanmakuCanvasOverlay),
            )
            .isAltModifierListenable!
            .value,
        isTrue,
      );
      final playTarget = _findDanmakuHit(tester);
      expect(playTarget, isNotNull);
      await tester.tapAt(playTarget!);
      await tester.pump();
      expect(find.byType(DanmakuInlineActionBar), findsOneWidget);

      // Window focus loss clears Alt state and the inline selection immediately.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.byType(DanmakuInlineActionBar), findsNothing);
      expect(
        tester
            .widget<DanmakuCanvasOverlay>(
              find.byType(DanmakuCanvasOverlay),
            )
            .isAltModifierListenable!
            .value,
        isFalse,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      // AltGr (Control + RightAlt) must not count as Alt and suppresses inline
      // interaction while playing.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
      await tester.pump();
      final altGrOverlay = tester.widget<DanmakuCanvasOverlay>(
        find.byType(DanmakuCanvasOverlay),
      );
      expect(altGrOverlay.isAltModifierListenable!.value, isFalse);
      expect(altGrOverlay.inlineInteractionEnabled, isFalse);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      // IME/text-input focus also disables Alt activation.
      final textField = find.byType(TextField).first;
      await tester.tap(textField);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      expect(
        tester
            .widget<DanmakuCanvasOverlay>(
              find.byType(DanmakuCanvasOverlay),
            )
            .isAltModifierListenable!
            .value,
        isFalse,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();

      // HDR stream locally updates the canvas widget.
      await tester.runAsync(() async {
        await harness.controller.danmakuSessionCoordinator
            .setHdrAdaptiveEnabled(true);
        await harness.controller.danmakuSessionCoordinator
            .setHdrAdaptiveStrength(0.8);
      });
      await tester.pump();
      harness.backend.emitHdr(DisplayHdrState.hdr);
      await tester.pump();
      final hdrOverlay = tester.widget<DanmakuCanvasOverlay>(
        find.byType(DanmakuCanvasOverlay),
      );
      expect(hdrOverlay.displayHdrState, DisplayHdrState.hdr);
      expect(hdrOverlay.hdrAdaptiveEnabled, isTrue);
      expect(hdrOverlay.hdrAdaptiveStrength, 0.8);
    },
  );

  testWidgets(
    'OSD expanded state bridges occlusion height to 2A subtitle avoidance and restores on hide',
    (tester) async {
      final harness = await _ShellHarness.create();
      addTearDown(harness.dispose);
      await harness.pumpShell(tester);
      await harness.openEpisode(
        tester,
        comments: <DanmakuComment>[_comment('c1', '普通弹幕')],
      );
      // Let the post-frame OSD occlusion report reach TrackPresentationCoordinator.
      await _waitFor(
        tester,
        () =>
            (int.tryParse(
                  harness.backend.properties['sub-margin-y-offset'] ?? '0',
                ) ??
                0) >
            0,
      );
      final shifted = int.parse(
        harness.backend.properties['sub-margin-y-offset']!,
      );
      expect(shifted, greaterThan(0));
      expect(harness.backend.properties['sub-margin-y'], '30');
      expect(
        harness.backend.writes.any((entry) => entry.$1 == 'sub-ass-override'),
        isFalse,
      );

      // Auto-hide collapses the OSD and restores the subtitle offset baseline.
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      await _waitFor(
        tester,
        () => harness.backend.properties['sub-margin-y-offset'] == '0',
      );
      expect(harness.backend.properties['sub-margin-y-offset'], '0');
      expect(harness.backend.properties['sub-margin-y'], '30');
    },
  );

  testWidgets(
    'profile export with LAN endpoints prompts for confirmation before writing',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('vela_w4_export_');
      addTearDown(() {
        try {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        } on FileSystemException {
          // Best-effort temp cleanup.
        }
      });
      final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path});
      Directory(dataDir.rootPath).createSync(recursive: true);
      final repo = await tester.runAsync(
        () => SqliteLibraryRepository.open(dataDir),
      );
      await tester.runAsync(() async {
        await repo!.m3Transaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'home-nas',
              kind: MediaSourceKind.privateCloud,
              protocol: MediaSourceProtocol.webdav,
              displayName: '家庭 NAS',
              baseUri: Uri.parse('http://192.168.1.10:5005'),
            ),
          );
        });
      });
      final service = VelaProfileBackupService(
        directory: Directory(dataDir.rootPath),
        repository: repo,
      );
      final harness = await _ShellHarness.create();
      addTearDown(harness.dispose);
      final exportPath = p.join(tempDir.path, 'w4-export.vela-profile');
      await harness.pumpShell(
        tester,
        profileBackupService: service,
        profileExportPicker: () async => exportPath,
      );

      Future<void> openDiagnostics() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }

      Future<void> tapExportUntilDialog() async {
        final exportButton = find.byKey(
          const ValueKey<String>('general-export-profile'),
        );
        await tester.ensureVisible(exportButton);
        await tester.pump();
        await tester.tap(exportButton);
        await tester.pump();
        for (
          var i = 0;
          i < 30 && find.textContaining('家庭内网').evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      await openDiagnostics();
      await tapExportUntilDialog();
      expect(find.textContaining('家庭内网'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(File(exportPath).existsSync(), isFalse);

      await tapExportUntilDialog();
      expect(find.textContaining('家庭内网'), findsOneWidget);
      await tester.tap(find.text('继续导出'));
      await tester.pump();
      for (var i = 0; i < 40 && !File(exportPath).existsSync(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(File(exportPath).existsSync(), isTrue);
      await tester.runAsync(() => repo!.close());
    },
  );
}
