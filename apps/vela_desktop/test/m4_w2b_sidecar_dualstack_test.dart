import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

const _endpoint = 'http://127.0.0.1:9321/token';

void main() {
  test('local HTTP errors, redirects, HTML and unrelated JSON are not healthy', () async {
    for (final (code, body) in [
      (404, '{"favorites":[]}'),
      (302, '[]'),
      (200, '<html>'),
      (200, '{}'),
      (200, '{"error":true}'),
    ]) {
      final client = DanmuApiSidecarClient(
        baseEndpoint: _endpoint,
        httpClient: MockClient((_) async => http.Response(body, code)),
        portOccupied: (_, _) async => true,
        startProcess: () async => fail('all ports busy'),
      );
      addTearDown(client.dispose);
      expect(await client.ensureSidecarAvailable(), isFalse);
      expect(client.lastFailureKind, SidecarFailureKind.portConflict);
      expect(client.activePort, isNull);
      expect(client.state, SidecarLifecycleState.stopped);
    }
  });

  test('backoff grows 15/30/60, caps, and resets on explicit retry or proxy change', () async {
    var now = DateTime.utc(2026);
    var starts = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: _endpoint,
      httpClient: MockClient((_) async => http.Response('', 503)),
      clock: () => now,
      probePort: () async => false,
      resolveSystemProxy: () async => const DanmuResolvedOutboundProxy(),
      startProcess: () async {
        starts++;
        throw const ProcessException('secret-path', [], 'private-token');
      },
    );
    addTearDown(client.dispose);
    for (final seconds in [15, 30, 60, 60]) {
      expect(client.inFailureBackoff, isFalse);
      expect(await client.ensureSidecarAvailable(), isFalse);
      expect(client.lastFailureKind, SidecarFailureKind.launch);
      expect(client.lastError, isNot(contains('private-token')));
      final reason = client.lastError;
      now = now.add(Duration(seconds: seconds - 1));
      expect(client.inFailureBackoff, isTrue);
      expect(await client.ensureSidecarAvailable(), isFalse);
      expect(client.lastError, reason);
      now = now.add(const Duration(seconds: 1));
    }
    expect(starts, 4);
    await client.ensureSidecarAvailable();
    await client.applyOutboundProxy(const DanmakuOutboundProxyConfig(mode: DanmakuOutboundProxyMode.system));
    expect(client.inFailureBackoff, isFalse);
    expect(starts, 5);
    await client.ensureSidecarAvailable();
    await client.resetBreakersAndReadBack();
    expect(client.inFailureBackoff, isFalse);
    await client.ensureSidecarAvailable();
    expect(starts, 7);
  });

  test('stop during both loopback probes cancels selection without spawning', () async {
    final entered = Completer<void>();
    final release = Completer<bool>();
    final hosts = <InternetAddress>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: _endpoint,
      httpClient: MockClient((_) async => http.Response('', 503)),
      portOccupied: (host, port) {
        hosts.add(host);
        if (hosts.length == 2) entered.complete();
        return release.future;
      },
      startProcess: () async => fail('superseded'),
    );
    addTearDown(client.dispose);
    final starting = client.ensureSidecarAvailable();
    await entered.future;
    final stopping = client.stop();
    release.complete(true);
    await stopping;
    expect(await starting, isFalse);
    expect(hosts, [InternetAddress.loopbackIPv4, InternetAddress.loopbackIPv6]);
    expect(client.activePort, isNull);
    expect(client.inFailureBackoff, isFalse);
  });

  // Opt in on the Windows QA host with --dart-define=VELA_NODE_TEST=true.
  if (const bool.fromEnvironment('VELA_NODE_TEST')) {
    for (final conflict in [false, true]) {
      test('real IPv6 wildcard conflict, owned Node, legacy proxy guard and shutdown (conflict=$conflict)', () async {
        final temp = await Directory.systemTemp.createTemp('vela_m4_node_');
        addTearDown(() => temp.delete(recursive: true));
        final ipv6 = conflict ? await ServerSocket.bind(InternetAddress.anyIPv6, 0, v6Only: true) : null;
        if (ipv6 != null) addTearDown(ipv6.close);
        final launcher = await File(p.join(temp.path, 'launcher')).create();
        await File(p.join(temp.path, '.env'))
            .writeAsString('PROXY_URL=http://legacy.invalid\nDANMU_API_ENABLE_PROXY=1\n');
        await File(p.join(temp.path, 'server.js')).writeAsString(r'''
const http = require('node:http');
process.loadEnvFile();
const env = process.env;
if (env.PROXY_URL !== '' || env.DANMU_API_HOST !== '127.0.0.1' ||
    env.DANMU_API_ENABLE_PROXY !== '0') process.exit(2);
const main = http.createServer((req, res) => {
  res.end(req.url === '/token/api/v2/favorite/list' ? '{"favorites":[]}' : '{}');
});
const proxy = http.createServer();
main.listen(Number(env.DANMU_API_PORT), env.DANMU_API_HOST, () => {
  try {
    proxy.once('listening', () => {
      if (proxy.address() !== null || proxy.listening) process.exit(3);
    });
    const ready = () => require('node:fs').writeFileSync('ready', 'ok');
    const handle = process.env.DANMU_API_PORT === '9321'
      ? proxy.listen(5321, '127.0.0.1', ready)
      : proxy.listen({port: '5321'}, ready);
    if (handle !== proxy) process.exit(4);
  } catch (error) {
    console.error(error);
    main.close(() => process.exit(1));
  }
});
process.on('SIGTERM', () => proxy.close(() => main.close(() => process.exit(0))));
''');
        late Process child;
        final client = DanmuApiSidecarClient(
          processStarter: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async =>
              child = await Process.start(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                includeParentEnvironment: includeParentEnvironment,
              ),
          baseEndpoint: 'http://127.0.0.1:${ipv6?.port ?? 9321}/token',
          launcherPath: launcher.path,
          sidecarLogPathOverride: p.join(temp.path, 'child.log'),
        );
        addTearDown(client.dispose);
        expect(await client.ensureSidecarAvailable(), isTrue, reason: client.lastError);
        expect(client.unhardenedSidecarDetected, isTrue);
        expect(client.usingFallbackPort, conflict);
        final selected = client.activePort!;
        expect(selected, conflict ? inInclusiveRange(9322, 9340) : equals(9321));
        expect(await File(p.join(temp.path, 'ready')).readAsString(), 'ok');
        final proof = await ServerSocket.bind(InternetAddress.loopbackIPv4, 5321);
        await proof.close();
        final http = HttpClient()..findProxy = (_) => 'DIRECT';
        try {
          final req = await http.getUrl(Uri.parse('http://127.0.0.1:$selected/token/api/v2/favorite/list'));
          expect((await req.close()).statusCode, 200);
        } finally {
          http.close(force: true);
        }
        await client.stop();
        expect(await child.exitCode, 0);
        expect(client.activePort, isNull);
        final released = await ServerSocket.bind(InternetAddress.loopbackIPv4, selected);
        await released.close();
      });
    }
  }

  test('automatic episode changes do not respawn during backoff', () async {
    var starts = 0;
    var probes = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: _endpoint,
      httpClient: MockClient((_) async {
        probes++;
        return http.Response('', 503);
      }),
      probePort: () async => false,
      startProcess: () async {
        starts++;
        return null;
      },
    );
    addTearDown(client.dispose);
    for (var i = 0; i < 10; i++) {
      expect(await client.ensureSidecarAvailable(), isFalse);
    }
    expect(starts, 1);
    expect(probes, 1);
    expect(client.lastError, isNotEmpty);
  });

  for (final healthy in [false, true]) {
    test('automatic Toast distinguishes service failure from empty search ($healthy)', () async {
      final temp = await Directory.systemTemp.createTemp('vela_m4_sidecar_');
      addTearDown(() => temp.delete(recursive: true));
      var checks = 0;
      final client = DanmuApiSidecarClient(
        baseEndpoint: _endpoint,
        httpClient: MockClient((req) async {
          final health = req.url.path.endsWith('/favorite/list');
          if (health) checks++;
          return http.Response(health ? '{"favorites":[]}' : '{}', healthy ? 200 : 503);
        }),
        probePort: () async => false,
      );
      final pipeline = VelaDanmakuPipeline(sidecarClient: client, userDanmakuDir: temp.path);
      addTearDown(pipeline.dispose);
      const item = MediaItem(
        id: 'ep1',
        providerId: 'local_file',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Orbit 01',
        locator: 'Orbit 01.mkv',
      );
      final toast = Completer<(String, String?)>();
      final coordinator = DanmakuSessionCoordinator(
        danmakuPipeline: pipeline,
        mediaProvider: _Provider(),
        readSession: () => (
          generation: 1,
          item: item,
          identity: null,
          playback: const PlaybackState(status: PlaybackStatus.playing),
          visible: true,
        ),
        readDisplayInfo: (_, _) => null,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onChanged: () {},
        publishToast: (title, {subtitle, kind = VelaToastKind.info}) {
          if (!toast.isCompleted) toast.complete((title, subtitle));
        },
        persistToDisk: false,
      );
      addTearDown(coordinator.dispose);
      coordinator.onMediaOpening();
      coordinator.loadForCurrent(item, 1);
      final result = await toast.future.timeout(const Duration(seconds: 5));
      expect(result.$1, healthy ? '未自动匹配到弹幕' : '弹幕服务启动失败');
      expect(result.$2, isNotEmpty);
      expect(result.$2, isNot(contains('token')));
      expect(coordinator.danmakuSearchPromptVersion, 0);
      if (!healthy) {
        expect(client.inFailureBackoff, isTrue);
        expect(coordinator.danmakuSidecarError, contains('弹幕服务启动失败'));
        final previous = client.lastError;
        expect(checks, 1);
        await coordinator.refreshCurrentDanmaku();
        expect(checks, 2);
        expect(client.lastError, previous);
      }
    });
  }
}

class _Provider extends Fake implements MediaSourceProvider {}
