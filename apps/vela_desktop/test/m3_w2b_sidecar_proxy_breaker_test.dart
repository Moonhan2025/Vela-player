import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/danmaku/sidecar_process_lifecycle.dart';

class _FakeProcess implements Process {
  final _stdoutController = StreamController<List<int>>.broadcast();
  final _stderrController = StreamController<List<int>>.broadcast();
  final _exitCompleter = Completer<int>();
  late final _stdinSink = _NullStdinSink(onClose: () => completeExit(0));
  bool killed = false;

  void emitStdout(String text) {
    if (!_stdoutController.isClosed) {
      _stdoutController.add(utf8.encode(text));
    }
  }

  void emitStderr(String text) {
    if (!_stderrController.isClosed) {
      _stderrController.add(utf8.encode(text));
    }
  }

  void completeExit(int code) {
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(code);
    }
    if (!_stdoutController.isClosed) {
      unawaited(_stdoutController.close());
    }
    if (!_stderrController.isClosed) {
      unawaited(_stderrController.close());
    }
  }

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    completeExit(-1);
    return true;
  }

  @override
  int get pid => 424242;

  @override
  Stream<List<int>> get stderr => _stderrController.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Stream<List<int>> get stdout => _stdoutController.stream;
}

class _NullStdinSink implements IOSink {
  _NullStdinSink({required this.onClose});

  final void Function() onClose;
  bool _closed = false;

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {}

  @override
  Future<void> close() async {
    if (!_closed) {
      _closed = true;
      onClose();
    }
  }

  @override
  Future<void> get done async {}

  @override
  Future<void> flush() async {}

  @override
  void write(Object? object) {}

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {}

  @override
  void writeCharCode(int charCode) {}

  @override
  void writeln([Object? object = '']) {}
}

class _MemoryLogSink implements IOSink {
  final StringBuffer buffer = StringBuffer();
  final _doneCompleter = Completer<void>();

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) => buffer.write(utf8.decode(data, allowMalformed: true));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {
    if (!_doneCompleter.isCompleted) _doneCompleter.complete();
  }

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  Future<void> flush() async {}

  @override
  void write(Object? object) => buffer.write(object ?? '');

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      buffer.write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => buffer.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) {
    buffer.writeln(object ?? '');
  }
}

Future<Directory> _createFakeSidecarLayout() async {
  final dir = await Directory.systemTemp.createTemp('vela_w2b_sidecar_');
  final launcher = File(p.join(dir.path, 'start_danmu_api.ps1'));
  await launcher.writeAsString('# launcher placeholder');
  final server = File(p.join(dir.path, 'danmu_api', 'server.js'));
  await server.parent.create(recursive: true);
  await server.writeAsString('// server placeholder');
  return dir;
}

void main() {
  for (final hardened in [false, true]) {
    test('D02 D09 D10 D12 managed protection=$hardened, proxy and aggregate health', () async {
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));
      if (hardened) {
        for (final marker in {
          'server.js': 'process.env.DANMU_API_ENABLE_PROXY',
          'worker.js': '/_vela/admin/sources',
          'apis/dandan-api.js': 'pipeline-deadline-v2',
          'utils/http-util.js': 'process.env.VELA_OUTBOUND_PROXY_URL',
          'utils/server-listen-util.js': "process.env.DANMU_API_HOST || '127.0.0.1'",
        }.entries) {
          final file = File(p.join(dir.path, 'danmu_api', marker.key));
          await file.parent.create(recursive: true);
          await file.writeAsString(marker.value);
        }
      }
      Map<String, String>? child;
      const proxy = 'socks5h://proxy.invalid:1234';
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        parentEnvironmentOverride: const {'Vela_Outbound_Proxy_Url': 'stale'},
        initialOutboundProxy: const DanmakuOutboundProxyConfig(mode: DanmakuOutboundProxyMode.system),
        resolveSystemProxy: () async => const DanmuResolvedOutboundProxy(proxyUrl: proxy),
        httpClient: MockClient((req) async {
          if (req.url.path.endsWith('/favorite/list')) return http.Response('', 503);
          if (req.url.path.contains('/_vela/admin/')) {
            return http.Response('{"apiVersion":1,"sources":[{"sourceKey":"bahamut","state":"timeout"}]}', 200);
          }
          return http.Response('{"animes":[{"animeId":1,"animeTitle":"Orbit","source":"renren"},'
              '{"animeId":2,"animeTitle":"Orbit","source":"animeko"}]}', 200);
        }),
        logSinkFactory: (_) => _MemoryLogSink(),
        portOccupied: (_, _) async => false,
        probePort: () async => true,
        processStarter: (exe, args, {workingDirectory, environment,
            includeParentEnvironment = true}) async {
          child = environment;
          return _FakeProcess();
        },
      );
      final pipeline = VelaDanmakuPipeline(sidecarClient: client);
      addTearDown(pipeline.dispose);
      final run = DanmuManualQuery();
      final hits = await pipeline.searchSidecarAnime('Orbit', query: run);
      expect(hits.map((h) => h.source), ['renren', 'animeko']);
      expect(client.unhardenedSidecarDetected, !hardened);
      expect(run.notice(hasResults: true), contains(hardened ? '已显示可用结果' : '缺少来源超时保护'));
      expect(child!['VELA_OUTBOUND_PROXY_URL'], proxy);
      expect(child!['Vela_Outbound_Proxy_Url'], proxy);
      expect(child!['PROXY_URL'], isEmpty);
      expect(child!['DANMU_API_ENABLE_PROXY'], '0');
    });
  }

  test('M4 late legacy admin 404 cannot restart a replacement on a new port', () async {
    final dir = await _createFakeSidecarLayout();
    addTearDown(() => dir.delete(recursive: true));
    final resetSent = Completer<void>();
    final reply = Completer<http.Response>();
    var launches = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://127.0.0.1:9321',
      launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('/reset')) {
          resetSent.complete();
          return reply.future;
        }
        return http.Response('', 503);
      }),
      logSinkFactory: (_) => _MemoryLogSink(),
      portOccupied: (_, port) async => port <= 9321 + launches,
      probePort: () async => true,
      processStarter: (exe, args, {workingDirectory, environment,
          includeParentEnvironment = true}) async {
        launches++;
        return _FakeProcess();
      },
    );
    addTearDown(client.dispose);
    expect(await client.ensureSidecarAvailable(), isTrue);
    expect(client.activePort, 9322);
    final reset = client.resetBreakersAndReadBack();
    await resetSent.future;
    await client.stop();
    expect(await client.ensureSidecarAvailable(), isTrue);
    reply.complete(http.Response('', 404));
    final report = await reset;
    expect(launches, 2);
    expect(client.activePort, 9323);
    expect(report.serverReset, isFalse);
  });

  test('M4 routes cached bindings, admin and breaker to the selected port until stop', () async {
    final dir = await _createFakeSidecarLayout();
    addTearDown(() => dir.delete(recursive: true));
    const primary = 'http://127.0.0.1:9321/token';
    const active = 'http://127.0.0.1:9323/token';
    const remote = 'https://remote.invalid';
    final calls = <http.Request>[];
    final binds = <(String, int)>[];
    final children = <_FakeProcess>[];
    var conflict = true;
    final client = DanmuApiSidecarClient(
      baseEndpoint: primary,
      serverEndpoints: const [(url: remote, label: 'other')],
      launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
      circuitFailureThreshold: 1,
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('/favorite/list')) return http.Response('', 503);
        calls.add(req);
        if (req.url.path.contains('/_vela/admin/')) {
          return http.Response('{"apiVersion":1,"sources":[]}', 200);
        }
        return http.Response('{}', req.url.path.endsWith('/comment/7') ? 503 : 200);
      }),
      logSinkFactory: (_) => _MemoryLogSink(),
      portOccupied: (host, port) async {
        binds.add((host.address, port));
        return conflict && ((host == InternetAddress.loopbackIPv4 && port == 9321) ||
            (host == InternetAddress.loopbackIPv6 && port == 9322));
      },
      probePort: () async => true,
      processStarter: (exe, args, {workingDirectory, environment,
          includeParentEnvironment = true}) async {
        final child = _FakeProcess();
        children.add(child);
        return child;
      },
    );
    addTearDown(client.dispose);
    await client.setManagedSourceEnabled('sample', false);
    expect(await client.ensureSidecarAvailable(), isTrue);
    expect(client.activePort, 9323);
    expect(client.usingFallbackPort, isTrue);
    expect(client.unhardenedSidecarDetected, isTrue);
    expect(client.servers.first.url, active);
    expect(binds, [
      for (final port in [9321, 9322, 9323]) ...[('127.0.0.1', port), ('::1', port)],
    ]);
    await client.searchAnime('Orbit');
    await client.matchAndFetch(sourceId: 'test', fileName: 'Orbit 01.mkv');
    await client.fetchBangumiEpisodes('42', server: primary);
    await client.fetchCommentsByDirectUrl('https://www.bilibili.com/video/BV1xx411c7mD',
        sourceId: 'test');
    await client.fetchCommentsByEpisodeId(7, sourceId: 'test', server: '$primary/');
    expect(client.isServerCircuitOpen(primary), isTrue);
    expect(client.isServerCircuitOpen(active), isTrue);
    final health = await client.fetchSourceHealthSnapshots();
    expect(health.first.displayName, contains('9323'));
    expect(health.first.consecutiveFailures, 1);
    expect((await client.resetBreakersAndReadBack()).serverReset, isTrue);
    expect(client.isServerCircuitOpen(active), isFalse);
    expect(calls.any((req) => req.url.host == 'remote.invalid'), isTrue);
    final local = calls.where((r) => r.url.host != 'remote.invalid');
    expect(local.map((r) => r.url.port), everyElement(9323));
    expect(local.map((r) => r.url.path), containsAll([
      '/token/api/v2/search/anime', '/token/api/v2/match',
      '/token/api/v2/bangumi/42', '/token/api/v2/comment/7', '/token/api/v2/comment',
      '/token/_vela/admin/sources/toggle', '/token/_vela/admin/sources',
      '/token/_vela/admin/sources/reset',
    ]));
    for (final req in calls) {
      expect(req.headers['X-Vela-Admin-Token'],
          req.url.path.contains('/_vela/admin/') ? client.adminToken : null);
    }
    await client.stop();
    expect(client.servers.first.url, primary);
    expect(client.activePort, isNull);
    conflict = false;
    await File(p.join(dir.path, 'danmu_api', 'server.js')).writeAsString(
      "const proxyEnabled = process.env.DANMU_API_ENABLE_PROXY === '1';",
    );
    expect(await client.ensureSidecarAvailable(), isTrue);
    expect(client.activePort, 9321);
    expect(client.usingFallbackPort, isFalse);
    // A proxy switch alone does not protect a search from a slow source.
    expect(client.unhardenedSidecarDetected, isTrue);
    children.last.completeExit(1);
    await pumpEventQueue();
    expect(client.activePort, isNull);
    expect(client.lastFailureKind, SidecarFailureKind.processExit);
    expect(await client.ensureSidecarAvailable(), isFalse);
    expect(children, hasLength(2));
  });

  test('managed startup respects config/.env source order', () async {
    final dir = await _createFakeSidecarLayout();
    addTearDown(() => dir.delete(recursive: true));
    final config = await Directory(p.join(dir.path, 'config')).create();
    await File(p.join(config.path, '.env')).writeAsString('SOURCE_ORDER=custom');
    final process = _FakeProcess();
    Map<String, String>? child;
    final client = DanmuApiSidecarClient(
      parentEnvironmentOverride: const {},
      baseEndpoint: 'http://127.0.0.1:9321',
      launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
      httpClient: MockClient((_) async => http.Response('', 503)),
      logSinkFactory: (_) => _MemoryLogSink(),
      portOccupied: (_, _) async => false,
      startupTimeout: const Duration(milliseconds: 20),
      probePort: () async => false,
      processStarter: (exe, args, {workingDirectory, environment,
          includeParentEnvironment = true}) async {
        child = environment;
        return process;
      },
    );
    addTearDown(client.dispose);
    await client.ensureSidecarAvailable();
    expect(child, isNotNull);
    expect(child!.containsKey('SOURCE_ORDER'), isFalse);
  });

  test('M4 full range uses OS allocation, rejects first IPv6 collision, then times out', () async {
    final dir = await _createFakeSidecarLayout();
    addTearDown(() => dir.delete(recursive: true));
    final ephemeral = <int>[];
    String? selected;
    final process = _FakeProcess();
    final client = DanmuApiSidecarClient(
      parentEnvironmentOverride: const {'SOURCE_ORDER': 'local'},
      baseEndpoint: 'http://127.0.0.1:9321',
      launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
      httpClient: MockClient((_) async => http.Response('', 503)),
      logSinkFactory: (_) => _MemoryLogSink(),
      portOccupied: (host, port) async {
        if (port >= 9321 && port <= 9340) return true;
        if (host == InternetAddress.loopbackIPv4) return false;
        ephemeral.add(port);
        return ephemeral.length == 1;
      },
      startupTimeout: const Duration(milliseconds: 20),
      probePort: () async => false,
      processStarter: (exe, args, {workingDirectory, environment,
          includeParentEnvironment = true}) async {
        expect(environment?.containsKey('SOURCE_ORDER'), isFalse);
        selected = environment!['DANMU_API_PORT'];
        return process;
      },
    );
    addTearDown(client.dispose);
    expect(await client.ensureSidecarAvailable(), isFalse);
    expect(ephemeral, hasLength(2));
    expect(selected, ephemeral.last.toString());
    expect(await process.exitCode, 0);
    expect(client.lastFailureKind, SidecarFailureKind.timeout);
    expect(client.inFailureBackoff, isTrue);
    expect(client.adminToken, isNull);
  });

  for (final race in [false, true]) {
    test(race ? 'M4 EADDRINUSE on launch reselects once' :
        'M4 IPv6-only foreign listener is not an external API', () async {
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));
      final children = <_FakeProcess>[];
      final ports = <String?>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321/token',
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        httpClient: MockClient((_) async => http.Response('', 503)),
        logSinkFactory: (_) => _MemoryLogSink(),
        portOccupied: (host, port) async =>
            !race && host == InternetAddress.loopbackIPv6 && port == 9321,
        probePort: () async => !race || children.length > 1,
        processStarter: (exe, args, {workingDirectory, environment,
            includeParentEnvironment = true}) async {
          final child = _FakeProcess();
          children.add(child);
          ports.add(environment?['DANMU_API_PORT']);
          if (race && children.length == 1) {
            Timer.run(() {
              child.emitStderr('listen EADDRINUSE :::9321\n');
              child.completeExit(1);
            });
          }
          return child;
        },
      );
      addTearDown(client.dispose);
      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(client.state, SidecarLifecycleState.running);
      expect(ports, [if (race) '9321', '9322']);
    });
  }

  group('M3 W2B Direct URL Policy & Transport', () {
    test('rejects unallowed/SSRF/local URLs before any HTTP or sidecar wake',
        () async {
      var httpCalls = 0;
      var processStarts = 0;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((req) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
        startProcess: () async {
          processStarts++;
          return _FakeProcess();
        },
      );
      addTearDown(client.dispose);

      const rejectedUrls = <String>[
        'http://www.bilibili.com/video/BV1xx411c7mD',
        'https://evil.untrusted.example/video/BV1xx411c7mD',
        'https://127.0.0.1/video/BV1xx411c7mD',
        'https://[::1]/video/BV1xx411c7mD',
        'https://user:pass@www.bilibili.com/video/BV1xx411c7mD',
        'local:98765',
        'https://www.bilibili.com/video/BV1xx411c7mD?token=abc',
        'https://www.bilibili.com/video/BV1xx411c7mD?offset=5',
        'https://www.bilibili.com/video/BV1xx411c7mD,https://v.qq.com/x/cover/abc.html',
      ];

      for (final url in rejectedUrls) {
        final result = await client.fetchCommentsByDirectUrl(
          url,
          sourceId: 'direct_test',
        );
        expect(result.errorCode, isNotNull, reason: 'should reject: $url');
        expect(result.comments, isEmpty);
      }
      expect(httpCalls, 0);
      expect(processStarts, 0);
      expect(client.state, SidecarLifecycleState.idle);
    });

    test('encodes validated direct URL once via Uri.queryParameters and parses comments',
        () async {
      final seenUris = <Uri>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((req) async {
          seenUris.add(req.url);
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(<String, Object?>{
                'comments': <Map<String, Object?>>[
                  <String, Object?>{'p': '12.5,1,16777215', 'm': '名场面'},
                ],
              }),
            ),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );
        }),
      );
      addTearDown(client.dispose);

      const target = 'https://www.bilibili.com/video/BV1xx411c7mD?p=2';
      final result = await client.fetchCommentsByDirectUrl(
        target,
        sourceId: 'direct_bili',
      );
      expect(result.isSuccess, isTrue);
      expect(result.platformId, 'bilibili');
      expect(result.canonicalTargetKey, isNotNull);
      expect(result.isRebuildable, isTrue);
      expect(result.comments, hasLength(1));
      expect(result.comments.first.text, '名场面');

      expect(seenUris, hasLength(1));
      final sent = seenUris.single;
      expect(sent.path, '/api/v2/comment');
      expect(sent.queryParameters['format'], 'json');
      expect(sent.queryParameters['url'], target);
      // Confirm single percent encoding (no `%25`).
      expect(sent.query, isNot(contains('%25')));
    });

    test('400/403 direct URL rejections do not open client breaker, while 5xx does',
        () async {
      var mode = 403;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        circuitFailureThreshold: 2,
        httpClient: MockClient((req) async {
          if (req.url.path == '/api/v2/comment' &&
              req.url.queryParameters.containsKey('url')) {
            return http.Response(
              jsonEncode(<String, Object?>{'errorCode': 'ssrf_blocked'}),
              mode,
            );
          }
          if (mode >= 500) {
            return http.Response('err', mode);
          }
          return http.Response(jsonEncode(<String, Object?>{'animes': []}), 200);
        }),
      );
      addTearDown(client.dispose);

      for (var i = 0; i < 4; i++) {
        final r = await client.fetchCommentsByDirectUrl(
          'https://www.bilibili.com/video/BV1xx411c7mD',
          sourceId: 'direct_reject',
        );
        expect(r.errorCode, 'ssrf_blocked');
      }
      expect(client.isServerCircuitOpen('http://127.0.0.1:9321'), isFalse);

      // Now simulate 502 server outage twice -> breaker opens.
      mode = 502;
      for (var i = 0; i < 2; i++) {
        final r = await client.fetchCommentsByDirectUrl(
          'https://www.bilibili.com/video/BV1xx411c7mD',
          sourceId: 'direct_502',
        );
        expect(r.errorCode, 'http_502');
      }
      expect(client.isServerCircuitOpen('http://127.0.0.1:9321'), isTrue);
    });
  });

  group('M3 W2B Isolated Outbound Proxy, Env Scrubbing & Generation Switching',
      () {
    test('off mode scrubs mixed-case inherited proxy env vars & never enables 5321',
        () async {
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));

      final capturedEnvs = <Map<String, String>>[];
      final capturedArgs = <List<String>>[];
      final processes = <_FakeProcess>[];
      final logSink = _MemoryLogSink();

      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        httpClient: MockClient((_) async => http.Response('', 503)),
        initialOutboundProxy: DanmakuOutboundProxyConfig.defaults,
        parentEnvironmentOverride: const <String, String>{
          'HTTP_PROXY': 'http://inherited:secret@proxy.bad:7897',
          'https_proxy': 'http://127.0.0.1:7897',
          'All_Proxy': 'socks5://127.0.0.1:7898',
          'PROXY_URL': 'http://127.0.0.1:5321',
          'NO_PROXY': 'evil.com',
        },
        processStarter: (
          exe,
          args, {
          workingDirectory,
          environment,
          includeParentEnvironment = true,
        }) async {
          expect(includeParentEnvironment, isTrue);
          capturedArgs.add(args);
          capturedEnvs.add(environment ?? const <String, String>{});
          final proc = _FakeProcess();
          processes.add(proc);
          return proc;
        },
        probePort: () async => processes.isNotEmpty,
        logSinkFactory: (_) => logSink,
      );
      addTearDown(() async {
        for (final proc in processes) {
          proc.completeExit(0);
        }
        await client.dispose();
      });

      final available = await client.ensureSidecarAvailable();
      expect(available, isTrue);
      expect(client.isManagedRunning, isTrue);
      expect(client.adminToken, matches(RegExp(r'^[0-9a-f]{64}$')));

      final env = capturedEnvs.single;
      expect(env['SOURCE_ORDER'], 'dandan,bilibili,bahamut,tencent,youku,iqiyi,imgo,'
          'animeko,renren,360,douban,hanjutv');
      expect(env['HTTP_PROXY'], '');
      expect(env['http_proxy'], '');
      expect(env['https_proxy'], '');
      expect(env['HTTPS_PROXY'], '');
      expect(env['All_Proxy'], '');
      expect(env['ALL_PROXY'], '');
      expect(env['PROXY_URL'], '');
      expect(env['DANMU_API_HOST'], '127.0.0.1');
      expect(env['DANMU_API_PORT'], '9321');
      expect(env['proxy_url'], '');
      expect(env['NO_PROXY'], '127.0.0.1,localhost,::1');
      expect(env['DANMU_API_ENABLE_PROXY'], '0');
      expect(env['VELA_OUTBOUND_PROXY_URL'], '');
      expect(env['VELA_ADMIN_TOKEN'], client.adminToken);
      expect(capturedArgs.single.join(' '), isNot(contains('7897')));
    });

    test('applyOutboundProxy respects idle/running/external/unchanged rules',
        () async {
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));

      final capturedEnvs = <Map<String, String>>[];
      final processes = <_FakeProcess>[];
      _FakeProcess? activeProcess;
      var externalReachable = false;

      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        httpClient: MockClient((_) async => http.Response('', 503)),
        processStarter: (
          exe,
          args, {
          workingDirectory,
          environment,
          includeParentEnvironment = true,
        }) async {
          capturedEnvs.add(environment ?? const <String, String>{});
          final proc = _FakeProcess();
          activeProcess = proc;
          unawaited(
            proc.exitCode.then((_) {
              if (identical(activeProcess, proc)) activeProcess = null;
            }),
          );
          processes.add(proc);
          return proc;
        },
        probePort: () async => externalReachable || activeProcess != null,
        logSinkFactory: (_) => _MemoryLogSink(),
      );
      addTearDown(() async {
        for (final proc in processes) {
          proc.completeExit(0);
        }
        await client.dispose();
      });

      // 1. Custom proxy with embedded credentials is rejected (even if allow flag set).
      final credReject = await client.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: 'http://alice:s3cr3tPass@proxy.internal:8080',
          allowCredentialsInCustomUrl: true,
        ),
      );
      expect(credReject.applied, isFalse);
      expect(credReject.warningCode, 'proxy_credentials_forbidden');
      expect(credReject.notice, isNot(contains('s3cr3tPass')));
      expect(credReject.notice, isNot(contains('alice')));
      expect(capturedEnvs, isEmpty);

      // 2. While idle, valid config updates stored proxy WITHOUT waking sidecar.
      final idleApply = await client.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: 'socks5h://127.0.0.1:10808',
        ),
      );
      expect(idleApply.applied, isTrue);
      expect(idleApply.restarted, isFalse);
      expect(client.state, SidecarLifecycleState.idle);
      expect(processes, isEmpty);

      // 3. Same fingerprint is a no-op.
      final noopApply = await client.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: 'socks5h://127.0.0.1:10808',
        ),
      );
      expect(noopApply.applied, isFalse);

      // 4. First real start consumes pending proxy & issues generation-1 token.
      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(processes, hasLength(1));
      final firstToken = client.adminToken;
      expect(capturedEnvs[0]['VELA_OUTBOUND_PROXY_URL'], 'socks5h://127.0.0.1:10808');

      // 5. While managed running, changing proxy restarts with new generation & token.
      final runningApply = await client.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: 'http://127.0.0.1:7897',
        ),
      );
      expect(runningApply.applied, isTrue);
      expect(runningApply.restarted, isTrue);
      expect(processes, hasLength(2));
      expect(capturedEnvs[1]['VELA_OUTBOUND_PROXY_URL'], 'http://127.0.0.1:7897');
      expect(client.adminToken, isNot(firstToken));

      // 6. When external, applyOutboundProxy NEVER kills or restarts external instance.
      await client.stop();
      processes.clear();
      externalReachable = true;
      final extClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((req) async {
          if (req.url.path == '/api/v2/favorite/list') {
            return http.Response('{"favorites":[]}', 200);
          }
          return http.Response('{}', 404);
        }),
        probePort: () async => true,
      );
      addTearDown(extClient.dispose);
      expect(await extClient.ensureSidecarAvailable(), isTrue);
      expect(extClient.state, SidecarLifecycleState.external);

      final extApply = await extClient.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: 'http://127.0.0.1:8888',
        ),
      );
      expect(extApply.applied, isTrue);
      expect(extApply.restarted, isFalse);
      expect(extApply.externalUntouched, isTrue);
      expect(extClient.state, SidecarLifecycleState.external);
    });

    test('parses Windows Registry PAC, SOCKS, HTTP, and credentialed system proxies safely',
        () async {
      final lifecycle = SidecarProcessLifecycle(
        primary: 'http://127.0.0.1:9321',
        launcherPath: '',
        transport: DanmuApiTransport(MockClient((_) async => http.Response('{}', 200))),
        clock: DateTime.now,
        idleTimer: Timer.new,
        startProcess: null,
        probePort: null,
        resetBreaker: (_) {},
        clearBreakers: () {},
        closeClient: () {},
      );
      addTearDown(lifecycle.dispose);

      // PAC script detected cleanly without silent swallow.
      final pac = lifecycle.parseWindowsRegistrySystemProxyOutput('''
HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings
    ProxyEnable    REG_DWORD    0x0
    AutoConfigURL    REG_SZ    http://127.0.0.1:7897/proxy.pac
''');
      expect(pac.hasProxy, isFalse);
      expect(pac.warningCode, 'pac_unsupported');
      expect(pac.notice, isNotEmpty);

      // SOCKS manual registry entry converts to socks5h://.
      final socks = lifecycle.parseWindowsRegistrySystemProxyOutput('''
    ProxyEnable    REG_DWORD    0x1
    ProxyServer    REG_SZ    socks=127.0.0.1:10808
''');
      expect(socks.hasProxy, isTrue);
      expect(socks.proxyUrl, 'socks5h://127.0.0.1:10808');

      // HTTP manual registry entry resolves cleanly.
      final httpReg = lifecycle.parseWindowsRegistrySystemProxyOutput('''
    ProxyEnable    REG_DWORD    0x1
    ProxyServer    REG_SZ    https=127.0.0.1:7897;http=127.0.0.1:7897
''');
      expect(httpReg.hasProxy, isTrue);
      expect(httpReg.proxyUrl, 'http://127.0.0.1:7897');

      // System proxy resolver hook surfacing auth warning when proxy has credentials.
      final authClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        resolveSystemProxy: () async => const DanmuResolvedOutboundProxy(
          proxyUrl: 'http://myUser:topSecret99@proxy.corp:3128',
        ),
      );
      addTearDown(authClient.dispose);
      final authApply = await authClient.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(mode: DanmakuOutboundProxyMode.system),
      );
      expect(authApply.applied, isTrue);
      expect(authApply.warningCode, 'proxy_auth_unsupported');
      expect(authApply.notice, isNot(contains('topSecret99')));
      expect(authApply.notice, isNot(contains('myUser')));
    });
  });

  group('M3 W2B Dual-Layer Breaker Reset, Readback & Source Toggles', () {
    test('managed running: pauses dispatch, advances generation, resets Dart+Node & reads back',
        () async {
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));

      final processes = <_FakeProcess>[];
      final events = <String>[];
      var serverFailures = 2;
      var serverCooldown = 45000;
      var hanjutvEnabled = true;
      var inFlightSearchStarted = Completer<void>();
      var releaseInFlightSearch = Completer<void>();
      var capturedAdminToken = '';
      _FakeProcess? activeProcess;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final bodyText = await utf8.decoder.bind(req).join();
        final tokenHeader = req.headers.value('x-vela-admin-token');

        if (req.uri.path == '/api/v2/favorite/list') {
          req.response
            ..statusCode = activeProcess != null ? 200 : 503
            ..write('{}');
          await req.response.close();
          return;
        }

        if (req.uri.path == '/_vela/admin/sources' && req.method == 'GET') {
          if (tokenHeader != capturedAdminToken) {
            req.response
              ..statusCode = 401
              ..write('{"errorCode":"unauthorized"}');
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'success': true,
              'apiVersion': 1,
              'sources': <Map<String, Object?>>[
                <String, Object?>{
                  'sourceKey': 'hanjutv',
                  'displayName': '韩剧TV',
                  'enabled': hanjutvEnabled,
                  'hitCount': 1,
                  'consecutiveFailures': serverFailures,
                  'cooldownRemainingMs': serverCooldown,
                  'state': !hanjutvEnabled
                      ? 'disabled'
                      : (serverCooldown > 0 ? 'cooldown' : 'unqueried'),
                  'errorCode': serverCooldown > 0 ? 'http_502' : null,
                },
              ],
            }));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/_vela/admin/sources/toggle' &&
            req.method == 'POST') {
          final json = jsonDecode(bodyText) as Map<String, Object?>;
          events.add('admin_toggle:${json['sourceKey']}=${json['enabled']}');
          if (json['sourceKey'] == 'hanjutv') {
            hanjutvEnabled = json['enabled'] != false;
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'success': true,
              'apiVersion': 1,
              'sources': <Map<String, Object?>>[
                <String, Object?>{
                  'sourceKey': 'hanjutv',
                  'displayName': '韩剧TV',
                  'enabled': hanjutvEnabled,
                  'hitCount': 1,
                  'consecutiveFailures': serverFailures,
                  'cooldownRemainingMs': serverCooldown,
                  'state': hanjutvEnabled ? 'unqueried' : 'disabled',
                  'errorCode': null,
                },
              ],
            }));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/_vela/admin/sources/reset' &&
            req.method == 'POST') {
          events.add('admin_reset');
          serverFailures = 0;
          serverCooldown = 0;
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'success': true,
              'apiVersion': 1,
              'sources': <Map<String, Object?>>[
                <String, Object?>{
                  'sourceKey': 'hanjutv',
                  'displayName': '韩剧TV',
                  'enabled': hanjutvEnabled,
                  'hitCount': 1,
                  'consecutiveFailures': 0,
                  'cooldownRemainingMs': 0,
                  'state': hanjutvEnabled ? 'unqueried' : 'disabled',
                  'errorCode': null,
                },
              ],
            }));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/api/v2/search/anime') {
          final kw = req.uri.queryParameters['keyword'] ?? '';
          if (kw == 'poison_late') {
            if (!inFlightSearchStarted.isCompleted) {
              inFlightSearchStarted.complete();
            }
            await releaseInFlightSearch.future;
            req.response
              ..statusCode = 502
              ..write('late_failure');
            await req.response.close();
            return;
          }
          if (kw == 'trip_client') {
            req.response
              ..statusCode = 503
              ..write('err');
            await req.response.close();
            return;
          }
        }

        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"animes":[]}');
        await req.response.close();
      });

      final endpoint = 'http://127.0.0.1:${server.port}';
      final client = DanmuApiSidecarClient(
        baseEndpoint: endpoint,
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        circuitFailureThreshold: 1,
        processStarter: (
          exe,
          args, {
          workingDirectory,
          environment,
          includeParentEnvironment = true,
        }) async {
          capturedAdminToken = environment?['VELA_ADMIN_TOKEN'] ?? '';
          final proc = _FakeProcess();
          activeProcess = proc;
          unawaited(
            proc.exitCode.then((_) {
              if (identical(activeProcess, proc)) activeProcess = null;
            }),
          );
          processes.add(proc);
          return proc;
        },
        probePort: () async => activeProcess != null,
        logSinkFactory: (_) => _MemoryLogSink(),
      );
      addTearDown(() async {
        for (final proc in processes) {
          proc.completeExit(0);
        }
        await client.dispose();
      });

      // Toggle off BEFORE launch -> must NOT start sidecar!
      await client.setManagedSourceEnabled('hanjutv', false);
      expect(client.state, SidecarLifecycleState.idle);

      // Launch managed sidecar -> post-launch sync must apply toggle override!
      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(events, contains('admin_toggle:hanjutv=false'));
      expect(hanjutvEnabled, isFalse);

      // Trip client endpoint breaker.
      await client.searchAnime('trip_client');
      expect(client.isServerCircuitOpen(endpoint), isTrue);

      // Re-clear once to start an overlapping in-flight failing call, then reset
      // mid-flight so stale generation is retired and cannot re-poison breaker.
      await client.resetBreakersAndReadBack();
      expect(client.isServerCircuitOpen(endpoint), isFalse);

      serverFailures = 2;
      serverCooldown = 45000;
      final staleSearchFuture = client.searchAnime('poison_late');
      await inFlightSearchStarted.future;

      final resetFuture = client.resetBreakersAndReadBack();
      // Give reset time to finish pausing + resetting, then let stale HTTP settle.
      final report = await resetFuture;
      releaseInFlightSearch.complete();
      final staleResults = await staleSearchFuture;

      expect(staleResults, isEmpty);
      expect(client.isServerCircuitOpen(endpoint), isFalse);
      expect(report.clientReset, isTrue);
      expect(report.serverReset, isTrue);
      expect(report.externalUntouched, isFalse);

      final hanjutvStatus =
          report.statuses.firstWhere((s) => s.sourceKey == 'hanjutv');
      expect(hanjutvStatus.providerManaged, isTrue);
      expect(hanjutvStatus.consecutiveFailures, 0);
      expect(hanjutvStatus.cooldownRemainingMs, 0);
      expect(hanjutvStatus.enabled, isFalse);
      expect(hanjutvStatus.state, DanmakuSourceHealthState.disabled);
    });

    test('idle, external, and legacy-404 managed reset behaviors stay exact',
        () async {
      // 1. Idle sidecar: never wakes child, only resets client breaker.
      var starts = 0;
      final idleClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        circuitFailureThreshold: 1,
        httpClient: MockClient((_) async => http.Response('err', 503)),
        startProcess: () async {
          starts++;
          return _FakeProcess();
        },
      );
      addTearDown(idleClient.dispose);
      await idleClient.searchAnime('fail');
      expect(idleClient.isServerCircuitOpen('http://127.0.0.1:9321'), isTrue);
      final idleReport = await idleClient.resetBreakersAndReadBack();
      expect(idleReport.clientReset, isTrue);
      expect(idleReport.serverReset, isFalse);
      expect(starts, 0);
      expect(idleClient.state, SidecarLifecycleState.idle);
      expect(idleClient.isServerCircuitOpen('http://127.0.0.1:9321'), isFalse);

      // 2. External sidecar: never kills/restarts/probes admin API, marks providerManaged=false.
      var adminHits = 0;
      final extClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        circuitFailureThreshold: 1,
        httpClient: MockClient((req) async {
          if (req.url.path.startsWith('/_vela/admin/')) {
            adminHits++;
            return http.Response('{}', 200);
          }
          if (req.url.path == '/api/v2/favorite/list') {
            return http.Response('{"favorites":[]}', 200);
          }
          return http.Response('err', 503);
        }),
        probePort: () async => true,
      );
      addTearDown(extClient.dispose);
      expect(await extClient.ensureSidecarAvailable(), isTrue);
      expect(extClient.state, SidecarLifecycleState.external);
      await extClient.searchAnime('fail');
      final extSnaps = await extClient.fetchSourceHealthSnapshots();
      expect(extSnaps, isNotEmpty);
      expect(extSnaps.every((s) => !s.providerManaged), isTrue);

      final extReset = await extClient.resetBreakersAndReadBack();
      expect(extReset.clientReset, isTrue);
      expect(extReset.serverReset, isFalse);
      expect(extReset.externalUntouched, isTrue);
      expect(extClient.state, SidecarLifecycleState.external);
      expect(adminHits, 0);

      // 3. Managed legacy sidecar (admin returns 404): restarts owned process.
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));
      final procs = <_FakeProcess>[];
      _FakeProcess? activeLegacyProc;
      final legacyClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        httpClient: MockClient((req) async {
          if (req.url.path == '/api/v2/favorite/list') {
            return http.Response('{}', activeLegacyProc != null ? 200 : 503);
          }
          if (req.url.path.startsWith('/_vela/admin/')) {
            return http.Response('not found', 404);
          }
          return http.Response('{}', 200);
        }),
        processStarter: (
          exe,
          args, {
          workingDirectory,
          environment,
          includeParentEnvironment = true,
        }) async {
          final proc = _FakeProcess();
          activeLegacyProc = proc;
          unawaited(
            proc.exitCode.then((_) {
              if (identical(activeLegacyProc, proc)) activeLegacyProc = null;
            }),
          );
          procs.add(proc);
          return proc;
        },
        probePort: () async => activeLegacyProc != null,
        logSinkFactory: (_) => _MemoryLogSink(),
      );
      addTearDown(() async {
        for (final p in procs) {
          p.completeExit(0);
        }
        await legacyClient.dispose();
      });

      expect(await legacyClient.ensureSidecarAvailable(), isTrue);
      expect(procs, hasLength(1));
      final legacyReset = await legacyClient.resetBreakersAndReadBack();
      expect(legacyReset.clientReset, isTrue);
      expect(legacyReset.serverReset, isTrue);
      expect(legacyReset.externalUntouched, isFalse);
      expect(legacyReset.warningCode, 'restarted_legacy_sidecar');
      expect(procs, hasLength(2));
    });
  });

  group('M3 W2B Multi-Encoding Credential & Direct-URL Sentinel Zero-Leak Guard',
      () {
    test('scrubs plaintext, url-encoded, base64, JSON-escaped & case variants in logs and errors',
        () async {
      final dir = await _createFakeSidecarLayout();
      addTearDown(() => dir.delete(recursive: true));

      const secretHost = 'secret-proxy.corp.internal:8888';
      const secretUrl = 'http://$secretHost';
      const rawAuthUrl = 'http://aliceUser:Ultra\$ecret99!@$secretHost';
      const directUrl = 'https://www.bilibili.com/video/BV1secret?secretToken=topTok123';
      final logSink = _MemoryLogSink();
      final procs = <_FakeProcess>[];
      var tokenFromEnv = '';

      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        launcherPath: p.join(dir.path, 'start_danmu_api.ps1'),
        initialOutboundProxy: const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: secretUrl,
        ),
        httpClient: MockClient((req) async => http.Response('server down', 502)),
        processStarter: (
          exe,
          args, {
          workingDirectory,
          environment,
          includeParentEnvironment = true,
        }) async {
          tokenFromEnv = environment?['VELA_ADMIN_TOKEN'] ?? '';
          final proc = _FakeProcess();
          procs.add(proc);
          return proc;
        },
        probePort: () async => procs.isNotEmpty,
        logSinkFactory: (_) => logSink,
      );
      addTearDown(() async {
        for (final p in procs) {
          p.completeExit(0);
        }
        await client.dispose();
      });

      expect(await client.ensureSidecarAvailable(), isTrue);
      // Register rejected credentialed URL & direct URL.
      await client.applyOutboundProxy(
        const DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: rawAuthUrl,
          allowCredentialsInCustomUrl: true,
        ),
      );
      final fetchRes = await client.fetchCommentsByDirectUrl(
        directUrl,
        sourceId: 'sentinel_test',
      );
      expect(fetchRes.errorCode, 'http_502');

      final b64 = base64Encode(utf8.encode('aliceUser:Ultra\$ecret99!'));
      final encAuthUpper = Uri.encodeComponent(rawAuthUrl).toUpperCase();
      final encAuthLower = Uri.encodeComponent(rawAuthUrl).toLowerCase();
      final jsonEscaped = rawAuthUrl.replaceAll('/', r'\/');
      final encDirect = Uri.encodeComponent(directUrl);

      final proc = procs.single;
      proc.emitStdout(
        'line1=$rawAuthUrl encU=$encAuthUpper encL=$encAuthLower\n',
      );
      proc.emitStderr(
        'auth=Basic $b64 json={"p":"$jsonEscaped"} tok=$tokenFromEnv\n',
      );
      proc.emitStdout(
        'direct=$directUrl q=$encDirect urlParam=https://example.com?url=$encDirect&x=1\n',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final logOutput = logSink.buffer.toString();
      final logLower = logOutput.toLowerCase();

      const forbiddenLiterals = <String>[
        'aliceUser',
        'Ultra\$ecret99!',
        secretHost,
        'topTok123',
        'BV1secret',
      ];
      for (final item in forbiddenLiterals) {
        expect(logLower, isNot(contains(item.toLowerCase())),
            reason: 'Log leaked $item');
        expect(
          logLower,
          isNot(contains(Uri.encodeComponent(item).toLowerCase())),
          reason: 'Log leaked URL-encoded $item',
        );
      }
      expect(logOutput, isNot(contains(b64)));
      expect(logOutput, isNot(contains(tokenFromEnv)));
      expect(logLower, isNot(contains(encAuthLower)));
      expect(logLower, isNot(contains(jsonEscaped.toLowerCase())));
    });

    test('transport exceptions strip direct URLs, admin tokens, and raw bodies',
        () async {
      const secretToken = 'deadbeef0123456789adminSecretTokenXYZ';
      const secretUrl = 'https://www.bilibili.com/video/BV1leakCheck99?p=3';
      const endpoint = (url: 'http://127.0.0.1:9321', label: 'local');

      for (final failure in <Object>[
        http.Response(
          'failed fetching $secretUrl via http://u:p@proxy.bad:8888 $secretToken',
          502,
        ),
        http.Response(
          jsonEncode(<String, Object?>{
            'errorCode': 'rejected $secretUrl $secretToken',
          }),
          403,
        ),
        const SocketException('socket failed for $secretUrl $secretToken'),
        TimeoutException('timeout $secretUrl'),
        const FormatException('bad json $secretUrl'),
      ]) {
        final mock = MockClient((_) async {
          if (failure is http.Response) return failure;
          throw failure;
        });
        addTearDown(mock.close);
        final transport = DanmuApiTransport(mock);

        await expectLater(
          transport.fetchCommentsByDirectUrl(
            endpoint,
            secretUrl,
            sourceId: 'leak_test',
            timeout: const Duration(seconds: 1),
          ),
          throwsA(
            predicate<Object>(
              (err) =>
                  !err.toString().contains('BV1leakCheck99') &&
                  !err.toString().contains('proxy.bad') &&
                  !err.toString().contains(secretToken),
            ),
          ),
        );

        await expectLater(
          transport.fetchManagedSourceStatuses(
            endpoint.url,
            secretToken,
          ),
          throwsA(
            predicate<Object>(
              (err) =>
                  !err.toString().contains(secretToken) &&
                  !err.toString().contains('BV1leakCheck99') &&
                  !err.toString().contains('proxy.bad'),
            ),
          ),
        );
      }
    });
  });
}
