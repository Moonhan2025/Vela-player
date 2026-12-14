import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeSurfaceHost;

class _Headless extends ControlCenterFakeSurfaceHost {
  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.texture;

  @override
  Future<int?> acquireNativeHandle() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // Real loopback servers in this isolated test process.
  final root = Platform.environment['VELA_QA_ROOT']!;
  late Directory session;
  late LibmpvPlanBPlayerBackend backend;
  late HttpServer origin;
  late String url;

  setUp(() async {
    session = await Directory.systemTemp.createTemp('vela-m2-auth-');
    addTearDown(() => session.delete(recursive: true));
    backend = LibmpvPlanBPlayerBackend(surfaceHost: _Headless(),
        mpvLogFile: p.join(session.path, 'mpv.log'));
    addTearDown(backend.dispose);
    await backend.initialize(PlayerBackendConfig(
      libmpvPath: p.join(root, 'dev', 'libmpv-2.dll'),
      vo: 'null', audioOutput: 'null', gpuApi: 'vulkan', hwdec: 'no',
      logLevel: BackendLogLevel.debug,
    ));
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    url = 'http://127.0.0.1:${origin.port}/movie.mkv';
  });

  final secret = 'w2b:+/=&${base64Url.encode(List.generate(24, (_) => Random.secure().nextInt(256)))}';
  final basic = base64Encode(utf8.encode('user:$secret'));
  final forms = [secret, basic, Uri.encodeComponent(secret)];
  final headers = {'X-Emby-Token': secret, 'X-MediaBrowser-Token': secret,
    'Authorization': 'Basic $basic', 'Cookie': 'id=${Uri.encodeComponent(secret)}'};
  void clean(Object? output) {
    expect(forms.where(output.toString().contains).length, 0);
  }

  Future<void> cleared() async {
    clean(mk.Media.cache[mk.Media.normalizeURI(url)]);
    clean(backend.currentState.currentUri);
    clean(backend.currentState.errorMessage);
    clean(backend.displayDiagnostics);
    expect(await backend.getEngineProperty('http-header-fields'), isEmpty);
  }
  final video = File(p.join(root, 'slow-pq-5s.mkv')).readAsBytesSync();
  for (final changed in [false, true]) {
    test('302 protected on preflight and playback changed=$changed', () async {
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => target.close(force: true));
      var hits = 0;
      var attempts = 0;
      target.listen((request) async {
        hits++;
        request.response.statusCode = 403;
        await request.response.close();
      });
      origin.listen((request) async {
        attempts++;
        if (!changed || attempts > 1) {
          request.response.statusCode = 302;
          request.response.headers.set('Location', 'http://127.0.0.1:${target.port}/file');
        }
        await request.response.close();
      });
      await expectLater(backend.open(MediaOpenRequest(uri: url, headers: headers)),
          changed ? throwsStateError : throwsA(isA<PlaybackConnectionFailure>()
              .having((error) => error.report.status, 'status',
                  ConnectionStatus.redirectedCrossOrigin)));
      expect(attempts, changed ? greaterThanOrEqualTo(2) : 1);
      expect(hits, 0);
    });
  }

  test('same URI A B anonymous and local', () async {
    final seen = <String?>[];
    origin.listen((request) async {
      seen.add(request.headers.value('X-Emby-Token'));
      request.response.add(video);
      await request.response.close();
    });
    for (final account in [secret, 'dummy-b', null, secret]) {
      seen.clear();
      await backend.open(MediaOpenRequest(uri: url,
        headers: {'X-Emby-Token': ?account},
      ));
      expect(seen.length, greaterThanOrEqualTo(account == null ? 1 : 2));
      expect(seen.every((value) => value == account), isTrue);
      await cleared();
    }
    await backend.open(MediaOpenRequest(uri: p.join(root, 'slow-pq-5s.mkv')));
    await cleared();
  });

  test('synchronous cancellation evicts a preexisting cache entry before IO', () async {
    final old = mk.Media(url, httpHeaders: headers);
    final pending = backend.open(MediaOpenRequest(uri: url, headers: headers));
    backend.cancelPendingOpen();
    await pending;
    expect(mk.Media.cache.containsKey(old.uri), isFalse);
    await cleared();
  });

  test('real headers, cache, debug logs, subtitle mount, stop and dispose', () async {
    final logs = <String>[];
    final observed = <bool>[];
    final sub = backend.logStream.listen((log) => logs.add('${log.prefix} ${log.message}'));
    addTearDown(sub.cancel);
    origin.listen((request) async {
      observed.add(headers.entries.every((e) => request.headers.value(e.key) == e.value));
      if (request.uri.path.endsWith('.srt')) {
        request.response.write('1\n00:00:00,000 --> 00:00:03,000\nHello\n');
      } else {
        request.response.add(video);
      }
      await request.response.close();
    });
    mk.Media(url, httpHeaders: const {'Authorization': 'Basic stale'});
    await backend.open(MediaOpenRequest(uri: url, headers: headers, autoPlay: false));
    await cleared();
    const key = (endpointId: 'nas', providerItemId: 'episode');
    final mounted = await backend.loadExternalSubtitle(
      generation: 1, current: () => (generation: 1, sourceKey: key, version: 'v'),
      descriptor: SubtitleFetchDescriptor(sourceKey: key, requiresAuthentication: true,
          track: RemoteSubtitleTrack(trackId: '1', format: 'srt'), version: 'v'),
      uri: Uri.parse(url).resolve('/track.srt'), headers: headers,
    );
    expect(mounted, isTrue);
    final count = int.parse((await backend.getEngineProperty('track-list/count'))!);
    final path = await backend.getEngineProperty('track-list/${count - 1}/external-filename');
    expect(path, isNotEmpty);
    clean(path);
    expect(File(path!).existsSync(), isTrue);
    await backend.stop();
    expect(File(path).existsSync(), isFalse);
    await cleared();
    await backend.open(MediaOpenRequest(uri: url, headers: headers));
    await cleared();
    await backend.disposeKeepingSurfaceHost();
    expect(observed.length, greaterThanOrEqualTo(5));
    expect(observed, everyElement(isTrue));
    clean(mk.Media.cache[mk.Media.normalizeURI(url)]);
    final logFile = File(p.join(session.path, 'mpv.log'));
    expect(await logFile.exists(), isTrue);
    clean(await logFile.readAsString());
    clean(logs);
  });

  test('same-origin redirect resolved once, comma in Emby header preserved', () async {
    const value = 'MediaBrowser Client="Vela", Device="Desktop"';
    final calls = <String>[];
    final values = <String?>[];
    origin.listen((request) async {
      calls.add(request.uri.path);
      values.add(request.headers.value('Authorization'));
      if (request.uri.path == '/movie.mkv') {
        request.response.statusCode = 307;
        request.response.headers.set('Location', '/final.mkv');
      } else {
        request.response.add(video);
      }
      await request.response.close();
    });
    await backend.open(MediaOpenRequest(uri: url, headers: const {'Authorization': value}));
    expect(calls.where((s) => s == '/movie.mkv'), hasLength(1));
    expect(calls.where((s) => s == '/final.mkv').length, greaterThanOrEqualTo(2));
    expect(values, everyElement(value));
    await cleared();
  });

  for (final failure in ['401', '500', 'disconnect', 'mpv']) {
    test('$failure then anonymous on same URL', () async {
      var recovering = false;
      final anonymous = <bool>[];
      origin.listen((request) async {
        if (recovering) {
          anonymous.add(headers.keys.every((k) => request.headers[k] == null));
          request.response.add(video);
        } else if (failure == 'disconnect') {
          (await request.response.detachSocket(writeHeaders: false)).destroy();
          return;
        } else if (failure == 'mpv') {
          request.response.add(List.filled(1024, 0));
        } else {
          request.response.statusCode = int.parse(failure);
        }
        await request.response.close();
      });
      await expectLater(backend.open(MediaOpenRequest(uri: url, headers: headers)),
          throwsA(isA<StateError>().having((e) {
            clean(e);
            return e.message;
          }, 'safe error', isNotEmpty)));
      await cleared();
      recovering = true;
      await backend.open(MediaOpenRequest(uri: url));
      expect(anonymous, isNotEmpty);
      expect(anonymous, everyElement(isTrue));
      await cleared();
    });
  }

  for (final action in ['probe', 'cancel', 'replace', 'stop', 'dispose']) {
    test('in-flight $action never carries headers into the next request', () async {
      final stalled = Completer<void>();
      var calls = 0;
      final anonymous = <bool>[];
      origin.listen((request) async {
        calls++;
        if (calls == (action == 'probe' ? 1 : 2)) {
          stalled.complete();
          return;
        }
        if (stalled.isCompleted) {
          anonymous.add(headers.keys.every((k) => request.headers[k] == null));
        }
        request.response.add(video);
        await request.response.close();
      });
      final opening = backend.open(MediaOpenRequest(uri: url, headers: headers));
      await stalled.future.timeout(const Duration(seconds: 3));
      clean(await backend.getEngineProperty('http-header-fields'));
      clean(mk.Media.cache[mk.Media.normalizeURI(url)]);
      switch (action) {
        case 'probe' || 'cancel':
          backend.cancelPendingOpen();
        case 'replace':
          await backend.open(MediaOpenRequest(uri: url));
        case 'stop':
          await backend.stop();
        case 'dispose':
          await backend.dispose();
      }
      await opening.timeout(const Duration(seconds: 3));
      clean(mk.Media.cache[mk.Media.normalizeURI(url)]);
      if (action == 'dispose') return;
      await cleared();
      if (action != 'replace') await backend.open(MediaOpenRequest(uri: url));
      expect(anonymous, isNotEmpty);
      expect(anonymous, everyElement(isTrue));
      await cleared();
    });
  }
}
