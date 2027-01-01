// Explicit headless regression using the isolated QA runtime.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeSurfaceHost;
import 'shell_osd_v091_wiring_test.dart' show buildOpenController;

class _Headless extends ControlCenterFakeSurfaceHost {
  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.texture;

  @override
  Future<int?> acquireNativeHandle() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['VELA_QA_ROOT']!;
  for (final action in [
    '404',
    'sequence',
    'replace',
    'home',
    'dispose',
    'timeout',
  ]) {
    test('real controller $action', () async {
      final backend = LibmpvPlanBPlayerBackend(surfaceHost: _Headless());
      await backend.initialize(
        PlayerBackendConfig(
          libmpvPath: p.join(root, 'dev', 'libmpv-2.dll'),
          vo: 'null',
          audioOutput: 'null',
          gpuApi: 'vulkan',
          hwdec: 'no',
          logLevel: BackendLogLevel.debug,
        ),
      );
      final ctrl = buildOpenController(backend);
      if (action != 'dispose') addTearDown(ctrl.dispose);
      await ctrl.initialize();
      final clock = Stopwatch();
      final received = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (!received.isCompleted) received.complete();
        if (action == 'sequence') {
          if (request.uri.path == '/slow.mkv') {
            await Future<void>.delayed(const Duration(milliseconds: 2200));
            request.response.add(
              await File(p.join(root, 'slow-pq-5s.mkv')).readAsBytes(),
            );
            await request.response.close();
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 1200));
        } else if (action != '404') {
          return;
        }
        debugPrint('controller response ms=${clock.elapsedMilliseconds}');
        request.response.statusCode = 404;
        await request.response.close();
      });
      final sub = backend.logStream.listen((log) {
        if (log.message.contains('loading failed')) {
          debugPrint('mpv log ms=${clock.elapsedMilliseconds}');
        }
      });
      addTearDown(sub.cancel);
      var failures = 0;
      ctrl.toastListenable.addListener(() {
        if (ctrl.activeToast?.title == '打开媒体失败') {
          failures++;
          debugPrint('toast ms=${clock.elapsedMilliseconds}');
        }
      });
      final url = 'http://127.0.0.1:${server.port}/fail.mkv?token=hidden';
      if (action == 'sequence') {
        final done = backend.stateStream.firstWhere(
          (s) => s.status == PlaybackStatus.completed,
        );
        await ctrl.openMediaItem(
          MediaItem(
            id: 'slow',
            providerId: 'fake',
            kind: MediaSourceKind.officialStream,
            displayTitle: 'slow.mkv',
            locator: 'http://127.0.0.1:${server.port}/slow.mkv',
          ),
        );
        await done.timeout(const Duration(seconds: 10));
        expect(ctrl.playbackEndState, isNotNull);
      }
      clock.start();
      final first = ctrl.openMediaItem(
        MediaItem(
          id: 'fail',
          providerId: 'fake',
          kind: MediaSourceKind.officialStream,
          displayTitle: url,
          locator: url,
        ),
      );
      await received.future.timeout(const Duration(seconds: 3));
      if (action == 'home') await ctrl.closeCurrentMedia();
      if (action == 'dispose') ctrl.dispose();
      if (action == 'replace') {
        await ctrl.openMediaItem(
          MediaItem(
            id: 'next',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'next',
            locator: p.join(root, 'slow-pq-5s.mkv'),
          ),
        );
      }
      await first;
      debugPrint('controller $action settled ms=${clock.elapsedMilliseconds}');
      if (action != 'timeout') {
        expect(clock.elapsedMilliseconds, lessThan(2000));
      }
      if (action == 'timeout') {
        expect(clock.elapsedMilliseconds, inInclusiveRange(9900, 12000));
      }
      if (action == 'dispose') return;
      expect(ctrl.openingMediaNotifier.value.isOpening, isFalse);
      expect(ctrl.mediaVisible, action == 'replace');
      if (action == '404' || action == 'sequence' || action == 'timeout') {
        expect(failures, 1);
        expect(ctrl.activeToast?.title, '打开媒体失败');
        expect(ctrl.activeToast?.subtitle, 'fail.mkv');
        expect(ctrl.playbackEndState, isNull);
        if (action == 'sequence') {
          expect(ctrl.recentWatch.single.displayTitle, 'slow.mkv');
          await ctrl.openMediaItem(
            MediaItem(
              id: 'recovery',
              providerId: 'fake',
              kind: MediaSourceKind.localFile,
              displayTitle: 'recovery.mkv',
              locator: p.join(root, 'slow-pq-5s.mkv'),
            ),
          );
          expect(ctrl.mediaVisible, isTrue);
          expect(ctrl.playbackState.isPlaying, isTrue);
          expect(ctrl.playbackEndState, isNull);
          expect(failures, 1);
        } else {
          expect(ctrl.recentWatch, isEmpty);
        }
      } else {
        expect(ctrl.activeToast?.title, isNot('打开媒体失败'));
      }
    });
  }

  for (final name in ['404', 'refused', 'slow']) {
    test('real open $name', () async {
      final backend = LibmpvPlanBPlayerBackend(surfaceHost: _Headless());
      addTearDown(backend.dispose);
      await backend.initialize(
        PlayerBackendConfig(
          libmpvPath: p.join(root, 'dev', 'libmpv-2.dll'),
          vo: 'null',
          audioOutput: 'null',
          gpuApi: 'vulkan',
          hwdec: 'no',
        ),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      final clock = Stopwatch();
      if (name == 'refused') {
        await server.close(force: true);
      } else {
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          if (name == 'slow') {
            await Future<void>.delayed(const Duration(milliseconds: 2400));
            request.response.add(
              await File(p.join(root, 'slow-pq-5s.mkv')).readAsBytes(),
            );
          } else {
            request.response.statusCode = 404;
          }
          debugPrint('$name response ms=${clock.elapsedMilliseconds}');
          await request.response.close();
        });
      }
      clock.start();
      final opening = backend.open(
        MediaOpenRequest(uri: 'http://127.0.0.1:$port/$name.mkv'),
      );
      if (name == 'slow') {
        await opening;
        expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(2400));
        expect(backend.currentState.isPlaying, isTrue);
      } else {
        await expectLater(opening, throwsStateError);
        expect(clock.elapsedMilliseconds, lessThan(2000));
      }
      debugPrint('$name open settled ms=${clock.elapsedMilliseconds}');
    });
  }
}
