import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const _item = MediaItem(
  id: 'stats-ep',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Stats Episode.mkv',
  locator: 'C:/videos/Stats Episode.mkv',
);

const _frierenItem = MediaItem(
  id: 'c:/videos/[ani] frieren - 01 [1080p].mkv',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: '[ANi] Frieren - 01 [1080p].mkv',
  locator: 'C:/videos/[ANi] Frieren - 01 [1080p].mkv',
);

const _frierenCandidate = BangumiSubjectCandidate(
  id: 400602,
  name: 'Frieren',
  nameCn: '葬送的芙莉莲',
);

void main() {
  testWidgets(
    'i temporary / T pinned semantics, 4s auto-hide, digits 1-4 untouched',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final engine = _FakeQualityEngine();
      final controller = _buildController(
        backend: _FakePlayerBackend(),
        engine: engine,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      MediaStatsOverlayMode mode() => tester
          .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
          .mode;

      expect(mode(), MediaStatsOverlayMode.hidden);

      // i: hidden -> temporary, auto-collapses after 4 seconds.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.temporary);
      expect(
        find.byKey(const ValueKey<String>('media-stats-overlay')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 4));
      expect(mode(), MediaStatsOverlayMode.hidden);

      // T: temporary -> pinned; pinned survives well past 4 seconds.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.pinned);
      await tester.pump(const Duration(seconds: 5));
      expect(mode(), MediaStatsOverlayMode.pinned);

      // digit1-4 keep their quality-slot semantics while the panel is open.
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(engine.requestedSlots, contains(1));
      expect(mode(), MediaStatsOverlayMode.pinned);

      // T: pinned -> hidden.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);

      // i while pinned also closes.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.pinned);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);

      // Ctrl+I is not hijacked.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);

      // digit1 with the panel hidden still switches slots.
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
      await tester.pump();
      expect(engine.requestedSlots.last, 0);
    },
  );

  testWidgets(
    'PageUp/PageDown cycle pages; Escape closes panel before fullscreen exit',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _buildController(backend: _FakePlayerBackend());
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(find.text('mpv 实测'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pump();
      expect(find.text('estimated-vf-fps'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pump();
      expect(find.text('bangumiSubjectId'), findsOneWidget);

      // Wraps around both directions.
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pump();
      expect(find.text('mpv 实测'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
      await tester.pump();
      expect(find.text('bangumiSubjectId'), findsOneWidget);

      await controller.toggleFullscreen();
      await tester.pump();
      expect(controller.windowState.isFullscreen, isTrue);

      // First Escape dismisses the panel, fullscreen stays.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(
        tester
            .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
            .mode,
        MediaStatsOverlayMode.hidden,
      );
      expect(controller.windowState.isFullscreen, isTrue);

      // Second Escape keeps the original fullscreen-exit semantics.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(controller.windowState.isFullscreen, isFalse);
    },
  );

  testWidgets(
    'copy button writes a three-page plain-text report to the clipboard',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      backend.properties.addAll(<String, String>{
        'video-codec': 'hevc',
        'video-params/w': '3840',
        'video-params/h': '2160',
        'video-params/pixelformat': 'yuv420p10',
        'container-fps': '23.976',
        'audio-codec': 'flac',
        'audio-params/samplerate': '48000',
        'audio-params/channel-count': '2',
        'file-format': 'matroska',
        'display-fps': '120.000',
        'demuxer-cache-duration': '42.5',
      });
      final controller = _buildController(backend: backend);
      addTearDown(controller.dispose);

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text']
                as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('media-stats-copy')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(copied, isNotNull);
      expect(copied, contains('文件声称 vs mpv 实测'));
      expect(copied, contains('[第 2 页 · 渲染与性能]'));
      expect(copied, isNot(contains('Plan B')));
      expect(copied, contains('标题识别 / 队列 / 弹幕'));
      expect(copied, contains('3840x2160'));
      expect(copied, contains('hevc'));
      expect(copied, contains('matroska'));
      expect(copied, contains('display-fps = 120.000'));
      expect(copied, contains('demuxer-cache-duration = 42.5'));
    },
  );

  testWidgets(
    'page 3 shows a stem-only primary title and keeps the raw filename',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _buildController(backend: _FakePlayerBackend());
      addTearDown(controller.dispose);

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text']
                as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      // Explicit episode identity keeps the display-info key stable across the
      // open-time history upsert (same key the title bar resolves).
      const item = MediaItem(
        id: 'stats-ep',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Stats Episode.mkv',
        locator: 'C:/videos/Stats Episode.mkv',
        episodeIdentity: MediaEpisodeIdentity(
          episodeKey: 'stats-ep',
          series: MediaIdentity(canonicalId: 'stats', title: 'Stats'),
          episodeIndex: 1,
        ),
      );
      await controller.openMediaItem(item, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      final overlay =
          find.byKey(const ValueKey<String>('media-stats-overlay'));
      expect(overlay, findsOneWidget);
      // Filename fallback (`Stats Episode.mkv`): 主标题 renders the stem only,
      // matching the title bar wording, while 原始文件名 keeps the raw name.
      expect(
        find.descendant(of: overlay, matching: find.text('Stats Episode')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: overlay, matching: find.text('Stats Episode.mkv')),
        findsOneWidget,
        reason: 'the raw filename row must stay untouched',
      );

      // The copied report mirrors page 3 instead of leaking the extension.
      await tester.tap(find.byKey(const ValueKey<String>('media-stats-copy')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(copied, isNotNull);
      expect(copied, contains('primaryTitle = Stats Episode\n'));
      expect(copied, isNot(contains('primaryTitle = Stats Episode.mkv')));
      expect(copied, contains('originalFileName = Stats Episode.mkv'));
    },
  );

  testWidgets(
    'page 1 and the copy report prefer video-params/hw-pixelformat',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      backend.properties.addAll(<String, String>{
        // NVDEC publishes the opaque `cuda` wrapper plus the real layout.
        'video-params/pixelformat': 'cuda',
        'video-params/hw-pixelformat': 'p010',
      });
      final controller = _buildController(backend: backend);
      addTearDown(controller.dispose);

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text']
                as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text('p010'), findsOneWidget);
      expect(find.text('cuda'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('media-stats-copy')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(copied, isNotNull);
      expect(copied, contains('实测=p010'));
      expect(copied, isNot(contains('实测=cuda')));
    },
  );

  testWidgets(
    'page 1 falls back to video-params/pixelformat without hw-pixelformat',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      backend.properties['video-params/pixelformat'] = 'yuv420p10';
      final controller = _buildController(backend: backend);
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text('yuv420p10'), findsOneWidget);
    },
  );

  testWidgets(
    'i/T stay shielded while typing, including inside the rename dialog',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final createdDir = await tester.runAsync<Directory>(() async {
        final created =
            await Directory.systemTemp.createTemp('vela_stats_rename_');
        for (final name in <String>['Show EP01.mkv', 'Show EP02.mkv']) {
          await File(p.join(created.path, name))
              .writeAsBytes(const <int>[0, 1, 2]);
        }
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final ep1 = p.join(dir.path, 'Show EP01.mkv').replaceAll('\\', '/');

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final controller = _buildController(
        backend: _FakePlayerBackend(),
        mediaProvider: provider,
        history: history,
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
        final item = await provider.createMediaItemFromPath(ep1);
        await controller.openMediaItem(item, showToast: false);
      });
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 120));

      MediaStatsOverlayMode mode() => tester
          .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
          .mode;

      // Typing in the danmaku capsule shields both shortcuts.
      await tester.enterText(find.byType(TextField), '正在输入');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // Open the queue drawer and long-press a tile to rename.
      await tester.tap(
        find.byKey(const ValueKey<String>('osd-episode-queue')),
      );
      // First pump starts the slide-in animation; the second settles it so the
      // tile is inside the viewport before the long-press hit test.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsOneWidget,
      );
      await tester.longPress(
        find.byKey(const ValueKey<String>('queue-entry-0')),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final field =
          find.byKey(const ValueKey<String>('display-rename-field'));
      expect(field, findsOneWidget);
      await tester.enterText(field, '我的显示名');
      await tester.pump();

      // The generic text-input guard also covers the dialog EditableText.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(mode(), MediaStatsOverlayMode.hidden);

      await tester.tap(
        find.byKey(const ValueKey<String>('display-rename-save')),
      );
      // First pump starts the dialog pop transition; the second removes the
      // faded-out EditableText from the tree.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final key = controller.displayIdentityKeyFor(ep1);
      final info = controller.displayInfoListenable.value[key];
      expect(info?.primaryTitle, '我的显示名');
      expect(info?.source, DisplayTitleSource.manualOverride);
      // Title bar and queue tile both pick the manual name up.
      expect(
        find.descendant(
          of: find.byType(CustomTitleBar),
          matching: find.text('我的显示名'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('episode-queue-drawer')),
          matching: find.text('我的显示名'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Chinese backfill + panel sampling: zero controller notifications, '
    'danmaku painter instance survives',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gate = Completer<List<BangumiSubjectCandidate>>();
      final client = _FakeBangumiClient((keyword) => gate.future);
      final controller = _buildController(
        backend: _FakePlayerBackend(),
        bangumiClient: client,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_frierenItem, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));
      // Drain open-path background work before counting notifications.
      await tester.pump(const Duration(milliseconds: 300));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();

      final painterFinder = find.descendant(
        of: find.byType(DanmakuCanvasOverlay),
        matching: find.byType(CustomPaint),
      );
      final painterBefore = tester.widget<CustomPaint>(painterFinder).painter;

      var notifications = 0;
      controller.addListener(() => notifications++);

      gate.complete(<BangumiSubjectCandidate>[_frierenCandidate]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // The title bar backfills the Chinese name through the standalone
      // listenable only.
      expect(find.text('葬送的芙莉莲'), findsWidgets);

      // Two 1s sampling ticks of the pinned panel.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      expect(notifications, 0);
      final painterAfter = tester.widget<CustomPaint>(painterFinder).painter;
      expect(identical(painterBefore, painterAfter), isTrue);

      // Page 3 contrasts identity vs display metadata.
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pump();
      expect(find.text('bangumiMatched'), findsOneWidget);
      expect(find.text('400602'), findsOneWidget);
      expect(notifications, 0);
    },
  );

  testWidgets(
    'mediaVisible=false forces the panel hidden and it stays hidden on reopen',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _buildController(backend: _FakePlayerBackend());
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(
        tester
            .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
            .mode,
        MediaStatsOverlayMode.pinned,
      );

      await controller.closeCurrentMedia();
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.mediaVisible, isFalse);
      expect(find.byType(MediaStatsOverlay), findsNothing);

      // Reopening must not resurrect the panel.
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        tester
            .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
            .mode,
        MediaStatsOverlayMode.hidden,
      );
      expect(
        find.byKey(const ValueKey<String>('media-stats-overlay')),
        findsNothing,
      );
    },
  );
}

VelaPlayerController _buildController({
  required _FakePlayerBackend backend,
  _FakeQualityEngine? engine,
  MediaSourceProvider? mediaProvider,
  LocalWatchHistoryStore? history,
  BangumiSearchClient? bangumiClient,
}) {
  final store = history ?? LocalWatchHistoryStore(persistToDisk: false);
  final provider = mediaProvider ?? _FakeMediaSourceProvider();
  return VelaPlayerController(
    runtimeConfig: _runtimeConfig,
    playerBackend: backend,
    qualityEngine: engine ?? _FakeQualityEngine(),
    danmakuPipeline: _FakeDanmakuPipeline(),
    mediaProvider: provider,
    identityResolver: provider is MediaIdentityResolver
        ? provider as MediaIdentityResolver
        : _FakeMediaSourceProvider(),
    historyStore: store,
    bangumiSearchClient: bangumiClient,
    titleMatcher: bangumiClient == null
        ? null
        : BangumiTitleMatcher(
            client: bangumiClient,
            overrideStore: store,
            minRequestInterval: Duration.zero,
          ),
  );
}

class _FakeBangumiClient implements BangumiSearchClient {
  _FakeBangumiClient(this.handler);

  Future<List<BangumiSubjectCandidate>> Function(String keyword) handler;
  final List<String> queries = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) {
    queries.add(cleanKeyword);
    return handler(cleanKeyword);
  }
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 4067078;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible && !logicalRect.isEmpty);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async {
    _state = _state.copyWith(isFullscreen: !_state.isFullscreen);
    if (!_controller.isClosed) _controller.add(_state);
    return _state.isFullscreen;
  }

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async => false;

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend() : surfaceHost = _FakeSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  final Map<String, String> properties = <String, String>{};
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  final List<String> openedUris = <String>[];
  int stopCount = 0;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    _telemetryController.add(
      const PlaybackTelemetry(
        vo: 'gpu-next',
        currentVo: 'gpu-next',
        gpuApi: 'vulkan',
        hwdec: 'nvdec',
        hwdecCurrent: 'nvdec',
      ),
    );
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openedUris.add(request.uri);
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: const Duration(minutes: 24),
      position: const Duration(seconds: 12),
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {
    _state = _state.copyWith(status: PlaybackStatus.playing);
    _stateController.add(_state);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    _state = _state.copyWith(position: position);
    _stateController.add(_state);
  }

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> stop() async {
    stopCount++;
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  final List<int> requestedSlots = <int>[];
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: '超分',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
    QualitySlotSpec(
      slotIndex: 2,
      name: '双擎',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
    QualitySlotSpec(
      slotIndex: 3,
      name: '实验',
      tier: QualityTier.custom,
      backend: QualityBackendKind.tensorRt,
      isExperimental: true,
    ),
  ];

  @override
  int get activeSlot => _slot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    requestedSlots.add(slotIndex);
    _slot = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 42,
    );
  }

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      switchSlot(slotIndex);

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async => null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream =>
      _sourcesController.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const <DanmakuSourceInfo>[],
      totalMergedCount: 0,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) => const <DanmakuComment>[];

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    return DanmakuSendResult(
      comment: DanmakuComment(
        id: 'self',
        sourceId: 'user_local',
        timestamp: request.timestamp,
        text: request.text,
        mode: request.mode,
        colorArgb: request.colorArgb,
        isSelf: true,
      ),
      persistedLocally: true,
      syncedUpstream: false,
    );
  }

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _FakeMediaSourceProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'fake';

  @override
  String get displayName => 'Fake';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => false;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
