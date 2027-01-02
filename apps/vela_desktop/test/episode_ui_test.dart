import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

void main() {
  testWidgets('D04 cold readiness cannot restart the 15 second deadline', (tester) async {
    final start = Completer<Process?>();
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://127.0.0.1:9321',
      httpClient: MockClient((_) async => http.Response('', 503)),
      portOccupied: (_, _) async => false,
      startProcess: () => start.future,
    );
    final controller = _buildSearchControllerFrom(client);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DanmakuSearchDialog(controller: controller, initialKeyword: 'Orbit'),
    )));
    await tester.pump(const Duration(seconds: 14));
    await tester.tap(find.text('搜索'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('未能响应'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    start.complete(null);
    await tester.pump();
    expect(find.textContaining('未能响应'), findsOneWidget);
    await tester.tap(find.text('搜索'));
    await tester.pump();
    expect(find.textContaining('启动失败'), findsOneWidget);
  });

  testWidgets('D14 closing media withdraws a pending manual request', (tester) async {
    final reply = Completer<http.Response>();
    final controller = _buildSearchController(MockClient((req) async {
      if (req.url.path.endsWith('/favorite/list')) return _jsonUtf8('{"success":true}');
      return reply.future;
    }));
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DanmakuSearchDialog(controller: controller, initialKeyword: 'Orbit'),
    )));
    await tester.pump();
    controller.danmakuSessionCoordinator.cancelLoad();
    await tester.pump();
    expect(find.textContaining('已取消查询'), findsOneWidget);
    reply.complete(_jsonUtf8('{"animes":[{"animeId":42,"animeTitle":"Old"}]}'));
    await tester.pump();
    expect(find.text('Old'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  for (final code in [429, 504, 503]) {
    testWidgets('D04 D10 D11 status $code is not a miss', (tester) async {
      final controller = _buildSearchController(MockClient((req) async {
        if (code != 503 && req.url.path.endsWith('/favorite/list')) return _jsonUtf8('{"success":true}');
        return http.Response('SocketException: private', code);
      }));
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        body: DanmakuSearchDialog(controller: controller, initialKeyword: 'Orbit'),
      )));
      await tester.pump();
      expect(find.textContaining(switch (code) {
        429 => '请求过于频繁',
        504 => '请求超时',
        _ => '未能响应',
      }), findsOneWidget);
      expect(find.textContaining('未搜到'), findsNothing);
      expect(find.textContaining('SocketException'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  }

  testWidgets('D02 D03 late source timeout preserves both streamed candidates', (tester) async {
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://127.0.0.1:9321/aggregate',
      serverEndpoints: const [(url: 'https://bahamut.invalid', label: 'Bahamut')],
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('/favorite/list')) return _jsonUtf8('{"success":true}');
        if (req.url.host == 'bahamut.invalid') return Completer<http.Response>().future;
        return _jsonUtf8('{"animes":[{"animeId":1,"animeTitle":"人人视频"},'
            '{"animeId":2,"animeTitle":"Animeko 镜像"}]}');
      }),
    );
    final controller = _buildSearchControllerFrom(client);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DanmakuSearchDialog(controller: controller, initialKeyword: 'Orbit'),
    )));
    await tester.pump();
    expect(find.text('正在检索其余源…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 8));
    expect(find.textContaining('已显示可用结果'), findsOneWidget);
    expect(find.text('人人视频'), findsOneWidget);
    expect(find.text('Animeko 镜像'), findsOneWidget);
    expect(find.text('正在检索其余源…'), findsNothing);
  });

  testWidgets('D04 D05 D06 D07 repeated searches, replacement, episode Enter and hard stop', (tester) async {
    final old = Completer<http.Response>();
    final episodes = Completer<http.Response>();
    final queries = <String>[];
    final controller = _buildSearchController(MockClient((request) async {
      if (request.url.path.endsWith('/favorite/list')) return _jsonUtf8('{"success":true}');
      if (request.url.path.contains('/bangumi/')) return episodes.future;
      final keyword = request.url.queryParameters['keyword']!;
      queries.add(keyword);
      if (keyword == 'old') return old.future;
      if (keyword == 'hang') return Completer<http.Response>().future;
      return _jsonUtf8('{"animes":[{"animeId":2,"animeTitle":"新番"}]}');
    }));
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: DanmakuSearchDialog(controller: controller, initialKeyword: 'old'),
    )));
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.text('搜索'));
      await tester.pump();
    }
    expect(queries, ['old']);
    Future<void> submit(String keyword) async {
      await tester.enterText(find.byType(TextField), keyword);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
    }
    await submit('new');
    old.complete(_jsonUtf8('{"animes":[{"animeId":1,"animeTitle":"旧番"}]}'));
    await tester.pump();
    expect(find.text('旧番'), findsNothing);
    await tester.tap(find.text('新番'));
    await tester.pump();
    await submit('hang');
    episodes.complete(_jsonUtf8('{"bangumi":{"episodes":[]}}'));
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('正在等待'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    expect(find.textContaining('请求超时'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await submit('hang');
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(find.textContaining('已取消'), findsOneWidget);
    await submit('new');
    expect(find.text('新番'), findsOneWidget);
  });

  testWidgets(
    'episode drawer reuses sibling queue order, current index and progress',
    (WidgetTester tester) async {
      final createdDir = await tester.runAsync<Directory>(() async {
        final created = await Directory.systemTemp.createTemp(
          'vela_queue_drawer_',
        );
        for (final name in <String>[
          'Show EP01.mkv',
          'Show EP02.mkv',
          'Show EP03.mkv',
        ]) {
          await File(p.join(created.path, name))
              .writeAsBytes(const <int>[0, 1, 2]);
        }
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final paths = <String>[
        for (final name in <String>[
          'Show EP01.mkv',
          'Show EP02.mkv',
          'Show EP03.mkv',
        ])
          p.join(dir.path, name).replaceAll('\\', '/'),
      ];

      final history = LocalWatchHistoryStore(persistToDisk: false);

      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      // initialize() reloads history from disk, so seed progress afterwards.
      await tester.runAsync(() async {
        await controller.initialize();
        await history.upsert(
          RecentWatchEntry(
            locator: paths[0],
            displayTitle: 'Show EP01.mkv',
            episodeKey: 'ep1',
            lastPosition: const Duration(minutes: 7),
            duration: const Duration(minutes: 24),
            lastOpenedAt: DateTime.now(),
          ),
        );
        await history.upsert(
          RecentWatchEntry(
            locator: paths[2],
            displayTitle: 'Show EP03.mkv',
            episodeKey: 'ep3',
            lastPosition: const Duration(minutes: 24),
            duration: const Duration(minutes: 24),
            lastOpenedAt: DateTime.now(),
          ),
        );
        final item = await provider.createMediaItemFromPath(paths[1]);
        await controller.openMediaItem(item);
      });

      final queue = controller.localQueueSnapshot();
      expect(queue.length, 3);
      expect(queue.currentIndex, 1);
      expect(queue.current?.item.displayTitle, 'Show EP02.mkv');
      expect(queue.hasNext, isTrue);
      expect(queue.next?.localPath, paths[2]);
      expect(
        controller.recentEntryForLocator(paths[0])?.progress,
        closeTo(7 / 24, 0.001),
      );
      expect(controller.playbackEndState, isNull);

      var closed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: EpisodeQueueDrawer(
                    controller: controller,
                    onClose: () => closed = true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));

      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsOneWidget,
      );
      expect(find.text('选集'), findsOneWidget);
      expect(find.textContaining('共 3 个视频'), findsOneWidget);
      expect(find.text('Show EP02'), findsOneWidget);
      expect(find.textContaining('正在播放'), findsOneWidget);
      // Unfinished episode keeps its percentage and resume indicator.
      expect(find.textContaining('29%'), findsOneWidget);
      expect(find.textContaining('续播'), findsOneWidget);
      // Completed episode shows a concise completion state without a percentage.
      expect(find.text('已看完'), findsOneWidget);
      expect(find.textContaining('已看完 ·'), findsNothing);
      expect(find.textContaining('100%'), findsNothing);

      // Clicking the scrim only closes the drawer (no media action at all).
      await tester.tapAt(const Offset(20, 300));
      await tester.pump();
      expect(closed, isTrue);

      // Esc is handled by the drawer's own focus scope as well.
      closed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: EpisodeQueueDrawer(
                    controller: controller,
                    onClose: () => closed = true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, isTrue);
    },
  );

  testWidgets(
    'completed state survives a trailing buffering/paused event',
    (WidgetTester tester) async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = _FakeMediaSourceProvider();
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
        await controller.openMediaItem(
          const MediaItem(
            id: 'latch-ep',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Latch Episode.mkv',
            locator: 'C:/videos/Latch Episode.mkv',
          ),
        );
      });

      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 20));
      expect(controller.playbackEndState, isNotNull);

      // media_kit follows completed=true with buffering=false; the backend
      // maps that to paused. The end page/card must not disappear.
      backend.emitStatus(PlaybackStatus.paused);
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        controller.playbackEndState,
        isNotNull,
        reason: 'terminal completed state must be latched',
      );

      backend.emitStatus(PlaybackStatus.playing);
      await tester.pump(const Duration(milliseconds: 20));
      expect(controller.playbackEndState, isNull);
    },
  );

  test('auto-next preference persists in a separate settings JSON', () async {
    final dir = await Directory.systemTemp.createTemp('vela_settings_');
    addTearDown(() => dir.delete(recursive: true));
    final path = p.join(dir.path, 'vela_settings.json');

    final first = AppSettingsStore(stateFilePath: path);
    await first.load();
    expect(first.autoNextEpisode, isTrue);
    await first.setAutoNextEpisode(false);

    final second = AppSettingsStore(stateFilePath: path);
    await second.load();
    expect(second.autoNextEpisode, isFalse);

    final decoded =
        jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
    expect(decoded['version'], 1);
    expect(
      (decoded['playback']! as Map<String, Object?>)['autoNextEpisode'],
      isFalse,
    );
    // The watch-history file must not be touched by settings writes.
    expect(File(p.join(dir.path, 'vela_state.json')).existsSync(), isFalse);
  });

  testWidgets(
    'end page shows without stopping the host and replay/queue keep it alive',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));

      const item = MediaItem(
        id: 'only-ep',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Only Episode.mkv',
        locator: 'C:/videos/Only Episode.mkv',
      );
      await controller.openMediaItem(item);
      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 80));

      // Merely showing the end page must not stop playback or hide the stage.
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsOneWidget,
      );
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);
      // Auto-next is immediate now; no countdown card exists any more.
      expect(find.textContaining('秒后自动播放'), findsNothing);
      expect(find.textContaining('即将播放下一集'), findsNothing);

      await tester.tap(find.byKey(const ValueKey<String>('end-queue')));
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsOneWidget,
      );
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey<String>('end-replay')));
      await tester.pump();
      expect(backend.seekCalls.last, Duration.zero);
      expect(backend.playCount, 1);
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);

      // Returning home is an explicit user action and may stop the backend.
      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.byKey(const ValueKey<String>('end-home')));
      await tester.pump(const Duration(milliseconds: 80));
      expect(backend.stopCount, 1);
      expect(controller.mediaVisible, isFalse);
    },
  );

  testWidgets(
    'auto-next hands off immediately without an intermediate surface',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final createdDir = await tester.runAsync<Directory>(() async {
        final created = await Directory.systemTemp.createTemp(
          'vela_auto_next_',
        );
        await File(p.join(created.path, 'Show EP01.mkv'))
            .writeAsBytes(const <int>[0]);
        await File(p.join(created.path, 'Show EP02.mkv'))
            .writeAsBytes(const <int>[0]);
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final ep1 = p.join(dir.path, 'Show EP01.mkv').replaceAll('\\', '/');

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
      });
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() async {
        final item = await provider.createMediaItemFromPath(ep1);
        await controller.openMediaItem(item);
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.hasNextLocalEpisode, isTrue);

      backend.emitCompleted();
      // First frame after completion: the handoff must never flash an end
      // page, a countdown card or a blocking dialog.
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsNothing,
      );
      expect(find.textContaining('秒后自动播放'), findsNothing);
      expect(find.textContaining('即将播放下一集'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(controller.mediaVisible, isTrue);

      await tester.pump(const Duration(milliseconds: 220));
      // Let the real local-file provider finish its async sibling scan/open.
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump(const Duration(milliseconds: 80));

      // Auto-next is immediate and seamless: the next episode is already open
      // and no intermediate surface was ever mounted.
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsNothing,
      );
      expect(controller.mediaVisible, isTrue);
      expect(backend.stopCount, 0);
      expect(controller.currentItem?.locator, endsWith('Show EP02.mkv'));
      expect(backend.openedUris.last, endsWith('Show EP02.mkv'));
    },
  );

  testWidgets(
    'auto-next off keeps the end page instead of advancing',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final createdDir = await tester.runAsync<Directory>(() async {
        final created = await Directory.systemTemp.createTemp(
          'vela_auto_next_off_',
        );
        await File(p.join(created.path, 'Show EP01.mkv'))
            .writeAsBytes(const <int>[0]);
        await File(p.join(created.path, 'Show EP02.mkv'))
            .writeAsBytes(const <int>[0]);
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final ep1 = p.join(dir.path, 'Show EP01.mkv').replaceAll('\\', '/');

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
        // In-memory settings store: the preference never touches disk here.
        await controller.setAutoNextEnabled(false);
        final item = await provider.createMediaItemFromPath(ep1);
        await controller.openMediaItem(item);
      });
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.hasNextLocalEpisode, isTrue);
      expect(controller.autoNextEnabled, isFalse);

      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 300));

      // With the switch off the shell must fall back to the end page and never
      // open the next episode behind the user's back.
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsOneWidget,
      );
      expect(find.text('本集播放结束'), findsOneWidget);
      expect(controller.currentItem?.locator, endsWith('Show EP01.mkv'));
      expect(backend.openedUris, hasLength(1));
      expect(backend.stopCount, 0);
      expect(find.textContaining('秒后自动播放'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets(
    'control center hosts playback settings and diagnostics in one shell',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'settings-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Settings Episode.mkv',
          locator: 'C:/videos/Settings Episode.mkv',
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      // The player settings entry lives in the bottom OSD action cluster and
      // now opens the control centre on the playback section.
      expect(
        find.byKey(const ValueKey<String>('osd-settings')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('control-center-playback-pane')),
        findsOneWidget,
      );
      expect(find.text('播放'), findsWidgets);
      expect(find.text('自动连播下一集'), findsOneWidget);
      expect(find.text('自动暂停'), findsOneWidget);
      expect(find.text('允许增强时倍速'), findsNothing);
      // No diagnostics telemetry may leak into the playback pane.
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsNothing,
      );
      expect(find.text('实时遥测'), findsNothing);
      expect(find.text('渲染窗口句柄'), findsNothing);
      expect(find.text('Plan B wid'), findsNothing);

      // Auto-next first, speed-lock permission second.
      final autoNextSwitch = find.byKey(
        const ValueKey<String>('playback-auto-next-switch'),
      );
      final allowSpeedSwitch = find.byKey(
        const ValueKey<String>('playback-allow-speed-switch'),
      );
      Switch switchIn(Finder row) => tester.widget<Switch>(
        find.descendant(of: row, matching: find.byType(Switch)),
      );
      expect(switchIn(autoNextSwitch).value, isTrue);
      await tester.tap(autoNextSwitch);
      await tester.pump(const Duration(milliseconds: 80));
      expect(controller.autoNextEnabled, isFalse);
      expect(switchIn(autoNextSwitch).value, isFalse);

      expect(find.text('自动连播跳过非正片'), findsNothing);
      await tester.tap(find.bySemanticsLabel('搜索设置'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      final search = find.descendant(of: find.byType(ControlCenterOverlay), matching: find.byType(TextField));
      await tester.enterText(search, '硬解');
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('硬解'), findsOneWidget);
      expect(find.byKey(const ValueKey('control-center-nav-subtitles')), findsNothing);

      // Mount the incoming pane, then finish the 280 ms transition before
      // checking which panels remain. Playback keeps scheduling frames.
      Future<void> finishPaneSwitch() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      await tester.tap(find.byKey(const ValueKey('control-center-nav-video')));
      await finishPaneSwitch();
      expect(find.text('允许增强时倍速'), findsOneWidget);
      // The speed-lock permission defaults to off and writes through.
      expect(switchIn(allowSpeedSwitch).value, isFalse);
      await tester.tap(allowSpeedSwitch);
      await tester.pump(const Duration(milliseconds: 80));
      expect(controller.allowSpeedWithEnhancement, isTrue);
      expect(switchIn(allowSpeedSwitch).value, isTrue);

      // The left rail is the only navigation: diagnostics is a sibling pane,
      // not a second drawer stacked on top of the settings one.
      await tester.ensureVisible(find.byKey(const ValueKey('control-center-nav-updatesAndDiagnostics')));
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-updatesAndDiagnostics')),
      );
      await finishPaneSwitch();
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsOneWidget,
      );
      expect(find.text('实时遥测'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('control-center-playback-pane')),
        findsNothing,
      );
      expect(find.text('自动连播下一集'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey<String>('control-center-diagnostics-pane'),
          ),
          matching: find.byType(Switch),
        ),
        findsNothing,
      );

      // Switching back on the rail does not close the centre or stack layers.
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-playback')),
      );
      await finishPaneSwitch();
      expect(
        find.byKey(const ValueKey<String>('control-center-playback-pane')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsNothing,
      );

      // Esc closes the single overlay; the old drawers no longer exist.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(ControlCenterOverlay), findsNothing);
    },
  );

  testWidgets(
    'Ctrl+Shift+D opens diagnostics center but never fires while typing',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'shortcut-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Shortcut Episode.mkv',
          locator: 'C:/videos/Shortcut Episode.mkv',
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      Future<void> pressCtrlShiftD() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump(const Duration(milliseconds: 120));
      }

      Finder diagnosticsPane() => find.byKey(
        const ValueKey<String>('control-center-diagnostics-pane'),
      );

      // While a text input (the danmaku capsule) has focus the shortcut must
      // be ignored entirely — IME input keeps working.
      await tester.enterText(find.byType(TextField), '正在输入');
      await tester.pump();
      await pressCtrlShiftD();
      expect(find.byType(ControlCenterOverlay), findsNothing);

      // Esc unfocuses the capsule; the shortcut now opens the control centre
      // straight on the diagnostics section.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await pressCtrlShiftD();
      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(diagnosticsPane(), findsOneWidget);
      // A second press closes it again (single-entry toggle habit).
      await pressCtrlShiftD();
      expect(find.byType(ControlCenterOverlay), findsNothing);
      expect(diagnosticsPane(), findsNothing);

      // Bare D keeps its existing danmaku-visibility semantics.
      final danmakuBefore = controller.danmakuVisible;
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.pump(const Duration(milliseconds: 80));
      expect(controller.danmakuVisible, !danmakuBefore);
      expect(find.byType(ControlCenterOverlay), findsNothing);
    },
  );

  testWidgets(
    'Ctrl+Shift+D collapses an open OSD popover before diagnostics opens',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _buildController(
        backend: _FakePlayerBackend(),
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'shortcut-popover-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Shortcut Popover Episode.mkv',
          locator: 'C:/videos/Shortcut Popover Episode.mkv',
        ),
        showToast: false,
      );
      await tester.pump(const Duration(milliseconds: 120));

      await tester.tap(find.text('原画'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('画质'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('osd-popover-scrim')),
        findsOneWidget,
      );

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));

      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsOneWidget,
      );
      expect(find.text('画质'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('osd-popover-scrim')),
        findsNothing,
        reason: 'the card must collapse instead of staying behind the drawer',
      );
    },
  );

  testWidgets(
    'Ctrl+D collapses an open OSD popover before the search modal opens',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _buildController(
        backend: _FakePlayerBackend(),
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'shortcut-search-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Shortcut Search Episode.mkv',
          locator: 'C:/videos/Shortcut Search Episode.mkv',
        ),
        showToast: false,
      );
      await tester.pump(const Duration(milliseconds: 120));

      await tester.tap(find.text('原画'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('画质'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));

      expect(find.byType(DanmakuSearchDialog), findsOneWidget);
      expect(controller.currentIdentity?.episodeIndex, 1);
      expect(tester.widget<DanmakuSearchDialog>(
        find.byType(DanmakuSearchDialog),
      ).guessedEpisodeNumber, isNull);
      expect(find.text('画质'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('osd-popover-scrim')),
        findsNothing,
        reason: 'the card must collapse instead of stacking under the modal',
      );

      // Transparent barrier dismisses the modal and gives the shell focus back.
      await tester.tapAt(const Offset(4, 4));
      await tester.pump(const Duration(milliseconds: 240));
      expect(find.byType(DanmakuSearchDialog), findsNothing);
    },
  );

  testWidgets(
    'Escape closes the control center while the S-01 ladder order holds',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _buildController(
        backend: _FakePlayerBackend(),
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'settings-esc-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Settings Esc Episode.mkv',
          locator: 'C:/videos/Settings Esc Episode.mkv',
        ),
        showToast: false,
      );
      await tester.pump(const Duration(milliseconds: 120));

      MediaStatsOverlayMode statsMode() => tester
          .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
          .mode;
      final playbackBefore = controller.playbackState.isPlaying;

      await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(ControlCenterOverlay), findsOneWidget);

      // Playback shortcuts are swallowed while the centre owns the keyboard:
      // T must not raise the i/T panel, Space must not pause.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(statsMode(), MediaStatsOverlayMode.hidden);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(controller.playbackState.isPlaying, playbackBefore);
      expect(find.byType(ControlCenterOverlay), findsOneWidget);

      // Ladder: the control centre closes before the i/T panel.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(ControlCenterOverlay), findsNothing);
      expect(statsMode(), MediaStatsOverlayMode.hidden);

      // The shell has the keyboard back: i opens the stats panel, the next
      // Escape still belongs to it ...
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(statsMode(), MediaStatsOverlayMode.temporary);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(statsMode(), MediaStatsOverlayMode.hidden);

      // ... and fullscreen exit keeps its original slot afterwards.
      await controller.toggleFullscreen();
      await tester.pump();
      expect(controller.windowState.isFullscreen, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(controller.windowState.isFullscreen, isFalse);
    },
  );

  testWidgets(
    'episode queue button sits in the bottom action cluster and opens the drawer',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final createdDir = await tester.runAsync<Directory>(() async {
        final created = await Directory.systemTemp.createTemp(
          'vela_queue_button_',
        );
        for (final name in <String>[
          'Show EP01.mkv',
          'Show EP02.mkv',
          'Show EP03.mkv',
        ]) {
          await File(p.join(created.path, name))
              .writeAsBytes(const <int>[0, 1, 2]);
        }
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final ep2 = p.join(dir.path, 'Show EP02.mkv').replaceAll('\\', '/');

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
        final item = await provider.createMediaItemFromPath(ep2);
        await controller.openMediaItem(item);
      });
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 120));

      final queueButton = find.byKey(
        const ValueKey<String>('osd-episode-queue'),
      );
      expect(queueButton, findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PlaybackOsdOverlay),
          matching: queueButton,
        ),
        findsOneWidget,
        reason: 'the queue entry belongs to the bottom OSD, not the title bar',
      );
      // Bottom action cluster: below the seekbar band, near the window bottom.
      expect(tester.getCenter(queueButton).dy, greaterThan(720 * 0.65));

      await tester.tap(queueButton);
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsOneWidget,
      );
      expect(find.textContaining('共 3 个视频'), findsOneWidget);
      expect(backend.stopCount, 0);

      await tester.tapAt(const Offset(20, 300));
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsNothing,
      );

      // Bilibili compact bars drop the queue entry instead of overflowing.
      await tester.binding.setSurfaceSize(const Size(640, 720));
      await tester.pump(const Duration(milliseconds: 120));
      expect(queueButton, findsNothing);
    },
  );

  testWidgets(
    'OSD quality pill uses plain-language label and renders emoji model subtitle safely',
    (WidgetTester tester) async {
      // 1920px so the control row renders full pills without compact collapse.
      await tester.binding.setSurfaceSize(const Size(1920, 1080));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // A real (empty) conf file makes toQualityRuntimeConfig() non-null so
      // initialize() loads the fake engine's emoji slot into the controller.
      final createdDir = await tester.runAsync<Directory>(() async {
        final created =
            await Directory.systemTemp.createTemp('vela_emoji_slot_');
        await File(p.join(created.path, 'animejanai.conf')).writeAsString('');
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));

      final backend = _FakePlayerBackend();
      final controller = VelaPlayerController(
        runtimeConfig: VelaRuntimeConfig(
          ajiRuntimeRoot: dir.path.replaceAll('\\', '/'),
          animejanaiConfPath:
              p.join(dir.path, 'animejanai.conf').replaceAll('\\', '/'),
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: '',
          danmuApiLauncherPath: '',
        ),
        playerBackend: backend,
        qualityEngine: _EmojiSlotQualityEngine(),
        danmakuPipeline: _FakeDanmakuPipeline(),
        mediaProvider: _FakeMediaSourceProvider(),
        identityResolver: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
      });
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'emoji-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Emoji Episode.mkv',
          locator: 'C:/videos/Emoji Episode.mkv',
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await controller.switchQualitySlot(1);
      await tester.pump(const Duration(milliseconds: 100));

      final name = _EmojiSlotQualityEngine.longName;
      expect(name.runes.length, 25);
      // Plain-language quality pill shows capability term without S-number clutter.
      expect(find.text('超分'), findsOneWidget);
      expect(find.text('S1 $name · 超分'), findsNothing);

      await tester.tap(find.text('超分'));
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('画质'), findsOneWidget);
      expect(find.text(name), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'fullscreen enter/exit keeps the transparent Plan B cutout',
    (WidgetTester tester) async {
      // DWM ghosting after leaving fullscreen is a Win32/DWM residue that a
      // widget test cannot observe; only the Flutter-side guard is covered
      // here (the stage cutout must stay alpha=1 and no overlay may cover
      // the native Vulkan host). Real-device recheck is still required.
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await controller.openMediaItem(
        const MediaItem(
          id: 'fullscreen-ep',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Fullscreen Episode.mkv',
          locator: 'C:/videos/Fullscreen Episode.mkv',
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      ColoredBox cutout() => tester.widget<ColoredBox>(
        find.byKey(const ValueKey<String>('plan-b-stage-cutout')),
      );
      expect(cutout().color, const Color(0x01000000));

      await tester.tap(find.byKey(const ValueKey<String>('osd-fullscreen')));
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.windowState.isFullscreen, isTrue);
      expect(find.byIcon(Icons.fullscreen_exit_rounded), findsOneWidget);
      expect(find.byIcon(Icons.close), findsNothing);
      expect(cutout().color, const Color(0x01000000));
      expect(find.byType(EmptyStageHome), findsNothing);
      expect(backend.openedUris, hasLength(1));
      expect(backend.stopCount, 0);

      await tester.tap(find.byKey(const ValueKey<String>('osd-fullscreen')));
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.windowState.isFullscreen, isFalse);
      expect(find.byIcon(Icons.close), findsOneWidget);
      expect(cutout().color, const Color(0x01000000));
      expect(backend.openedUris, hasLength(1));
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);
    },
  );

  testWidgets(
    'empty home stays an opaque mask across fullscreen toggles',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(EmptyStageHome), findsOneWidget);

      ColoredBox mask() => tester.widget<ColoredBox>(
        find.byKey(const ValueKey<String>('empty-stage-mask')),
      );
      expect(mask().color, const Color(0xFF0D0D0D));

      await controller.toggleFullscreen();
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.windowState.isFullscreen, isTrue);
      expect(find.byType(EmptyStageHome), findsOneWidget);
      expect(mask().color, const Color(0xFF0D0D0D));
      // The empty state must never expose the hidden Plan B host/desktop.
      expect(
        backend.surfaceHost.currentWindowState.isStageVisible,
        isFalse,
      );
      expect(
        find.byKey(const ValueKey<String>('plan-b-stage-cutout')),
        findsNothing,
      );

      await controller.toggleFullscreen();
      await tester.pump(const Duration(milliseconds: 120));
      expect(controller.windowState.isFullscreen, isFalse);
      expect(mask().color, const Color(0xFF0D0D0D));
      expect(find.byType(EmptyStageHome), findsOneWidget);
      expect(
        backend.surfaceHost.currentWindowState.isStageVisible,
        isFalse,
      );
    },
  );

  testWidgets(
    'danmaku search guides romaji/English aliases when Chinese misses',
    (WidgetTester tester) async {
      final controller = _buildSearchController(
        MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8('{"success":true}');
          }
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            return _jsonUtf8('{"animes":[]}');
          }
          return http.Response('{}', 404);
        }),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuSearchDialog(
              controller: controller,
              initialKeyword: '',
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), '孤独摇滚');
      await tester.tap(find.text('搜索'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();

      expect(find.textContaining('未搜到相关番剧'), findsOneWidget);
      expect(find.textContaining('中文关键词无结果时可尝试罗马音或英文别名'), findsOneWidget);
      expect(find.textContaining('Bocchi the Rock'), findsOneWidget);
      expect(find.textContaining('输入关键词后按 Enter'), findsNothing);
      await tester.tap(find.text('使用视频链接获取弹幕'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未搜到相关番剧'), findsNothing);
    },
  );

  testWidgets(
    'danmaku search calibrates episode numbers against episodeCount',
    (WidgetTester tester) async {
      final controller = _buildSearchController(
        MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8('{"success":true}');
          }
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            return _jsonUtf8(
              '{"animes":[{"bangumiId":"999","animeTitle":"Bocchi the Rock!",'
              '"typeDescription":"动漫","episodeCount":13}]}',
            );
          }
          if (request.url.path.endsWith('/api/v2/bangumi/999')) {
            return _jsonUtf8(
              '{"bangumi":{"episodes":[{"episodeId":10069,"episodeNumber":"4",'
              '"episodeTitle":"第4话"}]}}',
            );
          }
          return http.Response('{}', 404);
        }),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuSearchDialog(
              controller: controller,
              initialKeyword: 'Bocchi the Rock',
              guessedEpisodeNumber: 14,
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      await tester.tap(find.text('Bocchi the Rock!'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(
        find.byKey(const ValueKey<String>('danmaku-episode-calibration')),
        findsOneWidget,
      );
      expect(find.textContaining('官方共 13 集'), findsOneWidget);
      expect(find.textContaining('当前片源识别为第 14 集'), findsOneWidget);
      expect(find.textContaining('SP/OVA'), findsOneWidget);
      expect(find.textContaining('集号可能错位'), findsOneWidget);
    },
  );

  testWidgets(
    'danmaku search paints the first batch and folds slow sources at the tail',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // A gated slow endpoint keeps the second batch off-screen until the test
      // releases it, so "first batch closed the spinner" is deterministic.
      final slowGate = Completer<void>();
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321/fast',
        serverEndpoints: <DanmuServer>[
          (url: 'http://127.0.0.1:9321/slow', label: 'slow'),
        ],
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8('{"success":true}');
          }
          if (path.startsWith('/fast/api/v2/search/anime')) {
            return _jsonUtf8(
              '{"animes":[{"bangumiId":"101","animeTitle":"Fast Show",'
              '"episodeCount":12}]}',
            );
          }
          if (path.startsWith('/slow/api/v2/search/anime')) {
            await slowGate.future;
            return _jsonUtf8(
              '{"animes":[{"bangumiId":"202","animeTitle":"Slow Show",'
              '"episodeCount":24}]}',
            );
          }
          return http.Response('{}', 404);
        }),
      );
      addTearDown(client.dispose);
      final controller = _buildSearchControllerFrom(client);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuSearchDialog(
              controller: controller,
              initialKeyword: 'Show',
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();

      // First non-empty batch: painted at once, no full-area spinner left.
      expect(find.text('Fast Show'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('danmaku-anime-results')),
        findsOneWidget,
      );
      expect(find.text('正在查询弹幕服务…'), findsNothing);
      expect(find.text('正在查询 danmu_api 侧车…'), findsNothing);
      expect(find.text('正在检索其余源…'), findsOneWidget);
      final dialogRect = tester.getRect(find.byType(Dialog));
      // Sanity: the modal really is laid out (not a zero-size match), so the
      // equality checks below are meaningful.
      expect(dialogRect.height, greaterThan(300));

      slowGate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();

      // The late batch is parked behind the folded bar, never prepended.
      expect(find.text('Slow Show'), findsNothing);
      expect(find.textContaining('慢速源新返回 1 条结果'), findsOneWidget);
      expect(find.text('正在检索其余源…'), findsNothing);
      // Fixed-height viewport: one row and two deferred rows cannot resize the
      // dialog, so the modal top edge (and the first row) never jumps.
      expect(tester.getRect(find.byType(Dialog)), dialogRect);

      final firstRowTop = tester.getTopLeft(find.text('Fast Show')).dy;
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-deferred-results')),
      );
      await tester.pump();

      expect(find.text('Slow Show'), findsOneWidget);
      expect(find.textContaining('慢速源新返回'), findsNothing);
      expect(tester.getRect(find.byType(Dialog)), dialogRect);
      // Appending must not scroll or shift the row the user is reading.
      expect(tester.getTopLeft(find.text('Fast Show')).dy, firstRowTop);
      expect(
        tester.getTopLeft(find.text('Fast Show')).dy,
        lessThan(tester.getTopLeft(find.text('Slow Show')).dy),
      );
    },
  );

  testWidgets(
    'rapid second danmaku search discards the superseded batch',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final slowGate = Completer<void>();
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321/fast',
        serverEndpoints: <DanmuServer>[
          (url: 'http://127.0.0.1:9321/slow', label: 'slow'),
        ],
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8('{"success":true}');
          }
          if (path.startsWith('/fast/api/v2/search/anime')) {
            final isSecond =
                request.url.queryParameters['keyword'] == 'Second';
            final bangumiId = isSecond ? 302 : 301;
            final title = isSecond ? 'Second Show' : 'Fast Show';
            return _jsonUtf8(
              '{"animes":[{"bangumiId":"$bangumiId","animeTitle":"$title",'
              '"episodeCount":12}]}',
            );
          }
          if (path.startsWith('/slow/api/v2/search/anime')) {
            await slowGate.future;
            final keyword = request.url.queryParameters['keyword'];
            if (keyword == 'Second') {
              return _jsonUtf8('{"animes":[]}');
            }
            return _jsonUtf8(
              '{"animes":[{"bangumiId":"401","animeTitle":"Stale Slow Show",'
              '"episodeCount":12}]}',
            );
          }
          return http.Response('{}', 404);
        }),
      );
      addTearDown(client.dispose);
      final controller = _buildSearchControllerFrom(client);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuSearchDialog(
              controller: controller,
              initialKeyword: 'First',
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
      expect(find.text('Fast Show'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Second');
      await tester.tap(find.text('搜索'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();

      expect(find.text('Second Show'), findsOneWidget);
      expect(find.text('Fast Show'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('danmaku-anime-results')),
        findsOneWidget,
      );

      // Release the first query's slow endpoint: its batch must be discarded by
      // the generation fence, not deferred onto the second query's list.
      slowGate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();

      expect(find.text('Stale Slow Show'), findsNothing);
      expect(find.textContaining('慢速源新返回'), findsNothing);
      expect(find.text('Second Show'), findsOneWidget);
      expect(find.text('正在检索其余源…'), findsNothing);
    },
  );

  testWidgets(
    'danmaku dedup strength presets bind to the pipeline filter',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final pipeline = VelaDanmakuPipeline();
      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: '',
          danmuApiLauncherPath: '',
        ),
        playerBackend: _FakePlayerBackend(),
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: _FakeMediaSourceProvider(),
        identityResolver: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: PlaybackOsdOverlay(
                    controller: controller,
                    visible: true,
                    danmakuFocusNode: focusNode,
                    onUserInteraction: () {},
                    onLockAutoHideChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byIcon(Icons.tune_rounded));
      await tester.pump(const Duration(milliseconds: 220));

      expect(
        find.byKey(const ValueKey<String>('danmaku-dedup-strength')),
        findsOneWidget,
      );
      // The OSD defaults to the pipeline's standard strength.
      expect(controller.danmakuDedupStrength, DanmakuDedupStrength.standard);
      expect(pipeline.filterConfig.deduplicate, isTrue);

      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-dedup-aggressive')),
      );
      await tester.pump();
      expect(controller.danmakuDedupStrength, DanmakuDedupStrength.aggressive);
      expect(
        pipeline.filterConfig.dedupStrength,
        DanmakuDedupStrength.aggressive,
      );
      expect(controller.danmakuFilterConfig.deduplicate, isTrue);

      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-dedup-off')),
      );
      await tester.pump();
      expect(controller.danmakuDedupStrength, DanmakuDedupStrength.off);
      expect(pipeline.filterConfig.deduplicate, isFalse);

      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-dedup-standard')),
      );
      await tester.pump();
      expect(controller.danmakuDedupStrength, DanmakuDedupStrength.standard);
      expect(pipeline.filterConfig.deduplicate, isTrue);
    },
  );

  testWidgets(
    'OSD danmaku style popover sliders and switches update reactively without whole-stage rebuild',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final pipeline = VelaDanmakuPipeline();
      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: '',
          danmuApiLauncherPath: '',
        ),
        playerBackend: _FakePlayerBackend(),
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: _FakeMediaSourceProvider(),
        identityResolver: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);
      var stageNotifications = 0;
      controller.addListener(() => stageNotifications++);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: PlaybackOsdOverlay(
                    controller: controller,
                    visible: true,
                    danmakuFocusNode: focusNode,
                    onUserInteraction: () {},
                    onLockAutoHideChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byIcon(Icons.tune_rounded));
      await tester.pump(const Duration(milliseconds: 220));

      expect(find.text('弹幕样式与过滤'), findsOneWidget);
      expect(find.text('55%'), findsOneWidget);
      expect(find.text('38%'), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);
      expect(find.text('适中'), findsOneWidget);

      final areaSlider = find.byType(Slider).at(0);
      final opacitySlider = find.byType(Slider).at(1);
      final fontSlider = find.byType(Slider).at(2);
      final speedSlider = find.byType(Slider).at(3);

      tester.widget<Slider>(areaSlider).onChanged!(0.8);
      await tester.pump();
      expect(tester.widget<Slider>(areaSlider).value, closeTo(0.8, 0.001));
      expect(find.text('80%'), findsOneWidget);

      tester.widget<Slider>(opacitySlider).onChanged!(0.75);
      await tester.pump();
      expect(tester.widget<Slider>(opacitySlider).value, closeTo(0.75, 0.001));
      expect(find.text('75%'), findsOneWidget);

      tester.widget<Slider>(fontSlider).onChanged!(1.5);
      await tester.pump();
      expect(tester.widget<Slider>(fontSlider).value, closeTo(1.5, 0.001));
      expect(find.text('150%'), findsOneWidget);

      tester.widget<Slider>(speedSlider).onChanged!(1.6);
      await tester.pump();
      expect(tester.widget<Slider>(speedSlider).value, closeTo(1.6, 0.001));
      expect(find.text('快'), findsOneWidget);

      // Switches update immediately as well.
      final scaleSwitch = find.byType(Switch).at(0);
      final avoidSwitch = find.byType(Switch).at(1);
      final initialScale = tester.widget<Switch>(scaleSwitch).value;
      final initialAvoid = tester.widget<Switch>(avoidSwitch).value;
      await tester.ensureVisible(scaleSwitch);
      await tester.pump();
      await tester.tap(scaleSwitch);
      await tester.pump();
      await tester.ensureVisible(avoidSwitch);
      await tester.pump();
      await tester.tap(avoidSwitch);
      await tester.pump();
      expect(tester.widget<Switch>(scaleSwitch).value, !initialScale);
      expect(tester.widget<Switch>(avoidSwitch).value, !initialAvoid);

      // External updates (e.g. from Control Center) sync back into the OSD.
      controller.setDanmakuScrollSpeed(0.6);
      await tester.pump();
      expect(tester.widget<Slider>(speedSlider).value, closeTo(0.6, 0.001));
      expect(find.text('慢'), findsOneWidget);

      // Must not trigger whole-stage controller.notifyListeners().
      expect(stageNotifications, 0);
    },
  );
}

VelaPlayerController _buildController({
  required _FakePlayerBackend backend,
  required MediaSourceProvider mediaProvider,
  required LocalWatchHistoryStore historyStore,
}) {
  return VelaPlayerController(
    runtimeConfig: const VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: '',
      danmuApiLauncherPath: '',
    ),
    playerBackend: backend,
    qualityEngine: _FakeQualityEngine(),
    danmakuPipeline: _FakeDanmakuPipeline(),
    mediaProvider: mediaProvider,
    identityResolver: mediaProvider is MediaIdentityResolver
        ? mediaProvider as MediaIdentityResolver
        : _FakeMediaSourceProvider(),
    historyStore: historyStore,
  );
}

VelaPlayerController _buildSearchController(MockClient client) {
  return _buildSearchControllerFrom(
    DanmuApiSidecarClient(
      baseEndpoint: 'http://127.0.0.1:9321/87654321',
      httpClient: client,
    ),
  );
}

VelaPlayerController _buildSearchControllerFrom(
  DanmuApiSidecarClient client,
) {
  final history = LocalWatchHistoryStore(persistToDisk: false);
  return VelaPlayerController(
    runtimeConfig: const VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: 'http://127.0.0.1:9321/87654321',
      danmuApiLauncherPath: '',
    ),
    playerBackend: _FakePlayerBackend(),
    qualityEngine: _FakeQualityEngine(),
    danmakuPipeline: VelaDanmakuPipeline(sidecarClient: client),
    mediaProvider: _FakeMediaSourceProvider(),
    identityResolver: _FakeMediaSourceProvider(),
    historyStore: history,
  );
}

http.Response _jsonUtf8(String body) {
  return http.Response.bytes(
    utf8.encode(body),
    200,
    headers: const <String, String>{
      'content-type': 'application/json; charset=utf-8',
    },
  );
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

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  final List<String> openedUris = <String>[];
  final List<Duration> seekCalls = <Duration>[];
  int playCount = 0;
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
      const PlaybackTelemetry(vo: 'gpu-next', currentVo: 'gpu-next'),
    );
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openedUris.add(request.uri);
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      duration: const Duration(minutes: 24),
      position: const Duration(seconds: 12),
    );
    _stateController.add(_state);
  }

  void emitCompleted() {
    _state = _state.copyWith(
      status: PlaybackStatus.completed,
      position: _state.duration,
    );
    _stateController.add(_state);
  }

  void emitStatus(PlaybackStatus status) {
    _state = _state.copyWith(status: status);
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {
    playCount++;
    _state = _state.copyWith(status: PlaybackStatus.playing);
    _stateController.add(_state);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seekCalls.add(position);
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
  Future<String?> getEngineProperty(String name) async => '';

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
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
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
  Future<List<QualitySlotSpec>> loadProfile(
    QualityRuntimeConfig config,
  ) async => availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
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

/// Exposes an upscale slot whose conf name is 25 astral code points (emoji),
/// exercising the OSD pill's rune-safe truncation.
class _EmojiSlotQualityEngine extends _FakeQualityEngine {
  static final String longName = List.filled(25, '🌸').join();

  @override
  List<QualitySlotSpec> get availableSlots => <QualitySlotSpec>[
    const QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: longName,
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
  ];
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
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      item.id == 'shortcut-search-ep'
          ? const MediaEpisodeIdentity(
              episodeKey: 'film',
              episodeIndex: 1,
              series: MediaIdentity(canonicalId: 'film', title: 'Film'),
            )
          : null;
}
