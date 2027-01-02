import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_models.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_request_policy.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';

// Intercept only the flushed temp and its final rename. All bytes use the real directory.
class _ServiceTemp implements File {
  _ServiceTemp(this.file, this.code, this.failures, this.onDenied, {this.afterFlush});
  final File file;
  final int code, failures;
  final Future<void> Function()? onDenied;
  final Future<void> Function()? afterFlush;
  @override
  String get path => file.path;
  int replacements = 0;
  int writes = 0;

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) {
    expect(exclusive, isTrue);
    return file.create(recursive: recursive, exclusive: exclusive);
  }

  @override
  Future<File> writeAsString(String contents, {FileMode mode = FileMode.write,
      Encoding encoding = utf8, bool flush = false}) async {
    expect(flush, isTrue);
    writes++;
    await file.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
    await afterFlush?.call();
    return this;
  }

  @override
  Future<File> rename(String newPath) async {
    if (++replacements <= failures) {
      await onDenied?.call();
      throw FileSystemException('replacement blocked', newPath, OSError('busy', code));
    }
    return file.rename(newPath);
  }

  @override
  Future<bool> exists() => file.exists();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('External service host validation', () {
    for (final url in [
      'https://example.org',
      'https://api2.123.example.org:8443/v1',
      'http://127.0.0.1:8080',
      'http://localhost:8080',
      'http://[::1]:8080',
    ]) {
      test('accepts $url', () {
        expect(
          VelaRuntimeConfig.validateExternalDanmakuServiceUrl(url).isValid,
          isTrue,
        );
      });
    }
    for (final url in [
      for (final host in [
        '127.1',
        '127.0.1',
        '2130706433',
        '0177.0.0.1',
        '0x7f.0.0.1',
        '0x7f000001',
        '0X7F.00.0x0.1',
        '8.8.8.8',
        '[2001:db8::1]',
        '[::ffff:127.0.0.1]',
        'api.local',
        'api.internal.',
        'api.lan',
        'api.home.arpa.',
        'example.org.',
        'a..org',
        '-a.org',
        'a-.org',
        'a_b.org',
        '${'a' * 64}.org',
      ])
        'https://$host',
      'http://127.1:8080',
      'http://example.org:8080',
      'http://localhost',
    ]) {
      test('rejects $url', () {
        expect(
          VelaRuntimeConfig.validateExternalDanmakuServiceUrl(url).isValid,
          isFalse,
        );
      });
    }
  });

  group('Per-source circuit breaker isolation', () {
    test('subset source cooldown does not emit global 600s lockout banner', () {
      final query = DanmuManualQuery()
        ..observeManagedSources(const <DanmuManagedSourceStatus>[
          DanmuManagedSourceStatus(
            sourceKey: 'dandan',
            displayName: 'dandan',
            enabled: true,
            state: DanmakuSourceHealthState.cooldown,
            cooldownRemainingMs: 600000,
          ),
          DanmuManagedSourceStatus(
            sourceKey: 'bilibili',
            displayName: 'bilibili',
            enabled: true,
            state: DanmakuSourceHealthState.hit,
            hitCount: 5,
          ),
          DanmuManagedSourceStatus(
            sourceKey: 'animeko',
            displayName: 'animeko',
            enabled: true,
            state: DanmakuSourceHealthState.unqueried,
          ),
        ]);

      final withResults = query.notice(hasResults: true);
      expect(withResults, isNot(contains('600 秒')));
      expect(withResults, isNot(contains('弹幕来源暂不可用')));
      expect(withResults, contains('部分弹幕来源冷却中'));

      final empty = query.notice(hasResults: false);
      expect(empty, isNot(contains('600 秒')));
      expect(empty, isNot(contains('弹幕来源暂不可用')));
      expect(empty, contains('部分弹幕来源冷却中'));
    });

    test('all enabled sources in cooldown still reports lockout when empty', () {
      final query = DanmuManualQuery()
        ..observeManagedSources(const <DanmuManagedSourceStatus>[
          DanmuManagedSourceStatus(
            sourceKey: 'dandan',
            displayName: 'dandan',
            enabled: true,
            state: DanmakuSourceHealthState.cooldown,
            cooldownRemainingMs: 600000,
          ),
          DanmuManagedSourceStatus(
            sourceKey: 'bahamut',
            displayName: 'bahamut',
            enabled: true,
            state: DanmakuSourceHealthState.cooldown,
            cooldownRemainingMs: 420000,
          ),
          DanmuManagedSourceStatus(
            sourceKey: 'animeko',
            displayName: 'animeko',
            enabled: false,
            state: DanmakuSourceHealthState.disabled,
          ),
        ]);

      expect(query.allSourcesInCooldown, isTrue);
      expect(query.notice(hasResults: false), contains('600 秒'));
      expect(query.notice(hasResults: true), isNot(contains('600 秒')));
    });

    test('multi-endpoint cooldown does not block notice when healthy peer answers', () {
      final query = DanmuManualQuery();
      query.observe(
        DanmuServerOutcome<Object?>.skipped(errorCode: 'http_502'),
        const DanmuEndpointBreakerSnapshot(
          serverUrl: 'https://peer-a.example.com',
          serverLabel: 'A',
          isOpen: true,
          cooldownRemainingMs: 30000,
        ),
      );
      query.observe(
        DanmuServerOutcome<Object?>.success(const <Object>[]),
        const DanmuEndpointBreakerSnapshot(
          serverUrl: 'https://peer-b.example.com',
          serverLabel: 'B',
        ),
      );

      expect(query.notice(hasResults: false), isNot(contains('弹幕来源暂不可用')));
      expect(query.notice(hasResults: true), isNot(contains('30 秒')));
    });
  });

  group('External endpoint search timeout', () {
    test('external HTTPS endpoint uses >=20s request timeout and >=25s deadline', () {
      expect(
        DanmuRequestPolicy.externalSearchRequestTimeout,
        greaterThanOrEqualTo(const Duration(seconds: 20)),
      );
      expect(
        DanmuRequestPolicy.externalSearchDeadline,
        greaterThanOrEqualTo(const Duration(seconds: 25)),
      );
      expect(
        DanmuRequestPolicy.isExternalEndpointUrl('https://danmu.example.com'),
        isTrue,
      );
      expect(
        DanmuRequestPolicy.isExternalEndpointUrl('http://127.0.0.1:9321'),
        isFalse,
      );
      expect(
        DanmuRequestPolicy.isExternalEndpointUrl('http://hang-a.invalid:9321'),
        isFalse,
      );
    });

    test('external searchAnime succeeds past 8s and waits up to 20s+', () async {
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'https://danmu.example.com',
        httpClient: MockClient((request) async {
          expect(request.url.path, contains('/api/v2/search/anime'));
          return http.Response(
            jsonEncode(<String, Object?>{
              'animes': <Map<String, Object?>>[
                <String, Object?>{'animeId': 7, 'animeTitle': 'Slow External'},
              ],
            }),
            200,
          );
        }),
      );
      addTearDown(client.dispose);

      final query = DanmuManualQuery()..start(const Duration(seconds: 25));
      final hits = await client.searchAnime('Slow', query: query);
      expect(hits, hasLength(1));
      expect(hits.single.animeTitle, 'Slow External');
      expect(query.cap(const Duration(seconds: 20)), greaterThan(const Duration(seconds: 19)));
    });
  });

  group('VELA_BANGUMI_BASE_URL sidecar environment', () {
    late Directory tempDir;
    late File launcherFile;
    late VelaNetworkSettings originalSettings;

    setUp(() async {
      originalSettings = VelaNetworkSettingsStore.instance.value;
      tempDir = await Directory.systemTemp.createTemp('vela_w2c_env_');
      final apiDir = Directory('${tempDir.path}/danmu_api');
      await apiDir.create(recursive: true);
      await File('${apiDir.path}/server.js').writeAsString('// stub');
      launcherFile = File('${tempDir.path}/start_hidden.vbs');
      await launcherFile.writeAsString("' stub");
    });

    tearDown(() async {
      await VelaNetworkSettingsStore.instance.setBangumiBaseUrl(
        originalSettings.bangumiBaseUrl,
      );
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<Map<String, String>> captureChildEnv() async {
      Map<String, String>? captured;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:19321',
        launcherPath: launcherFile.path,
        probePort: () async => true,
        portOccupied: (_, _) async => false,
        parentEnvironmentOverride: const <String, String>{},
        processStarter: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
          captured = Map<String, String>.from(environment ?? const {});
          return null;
        },
      );
      addTearDown(client.dispose);
      await client.ensureSidecarAvailable();
      return captured ?? const <String, String>{};
    }

    test('passes VELA_BANGUMI_BASE_URL when custom bangumiBaseUrl is configured', () async {
      await VelaNetworkSettingsStore.instance.setBangumiBaseUrl(
        'https://bgm-proxy.example.com/',
      );
      final env = await captureChildEnv();
      expect(env['VELA_BANGUMI_BASE_URL'], 'https://bgm-proxy.example.com');
    });

    test('omits VELA_BANGUMI_BASE_URL under official default', () async {
      await VelaNetworkSettingsStore.instance.resetBangumiBaseUrl();
      final env = await captureChildEnv();
      expect(env.containsKey('VELA_BANGUMI_BASE_URL'), isFalse);
    });
  });

  group('VelaRuntimeConfig external danmaku service validation & persistence', () {
    test('accepts public HTTPS and explicit loopback HTTP, rejects unsafe URLs', () {
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('https://danmu.example.com/').normalizedUrl,
        'https://danmu.example.com',
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('http://127.0.0.1:9321/').normalizedUrl,
        'http://127.0.0.1:9321',
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('http://localhost:8080').normalizedUrl,
        'http://localhost:8080',
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('http://danmu.example.com').isValid,
        isFalse,
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('http://127.0.0.1').isValid,
        isFalse,
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('https://user:pass@danmu.example.com').isValid,
        isFalse,
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('https://danmu.example.com?token=1').isValid,
        isFalse,
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('https://127.0.0.1').isValid,
        isFalse,
      );
      expect(
        VelaRuntimeConfig.validateExternalDanmakuServiceUrl('https://danmu.example.com\n').isValid,
        isFalse,
      );
    });

    Future<File> save(File file) => VelaRuntimeConfig.persistDanmakuServices(
      filePath: file.path,
      activeEndpoint: 'https://danmu.example.com/',
      servers: const [],
    );
    for (final entry in {
      'truncated': utf8.encode('{"defaultHwdec":"nvdec"'),
      'array': utf8.encode('[1]'),
      'null': utf8.encode('null'),
      'empty': <int>[],
      'invalid UTF-8': [0xff, 0x80],
    }.entries) {
      test('persistDanmakuServices refuses ${entry.key} without overwriting', () async {
        final dir = await Directory.systemTemp.createTemp('vela_cfg_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/vela_runtime.json');
        await file.writeAsBytes(entry.value);
        await expectLater(save(file), throwsA(anyOf(isA<FormatException>(), isA<FileSystemException>())));
        expect(await file.readAsBytes(), entry.value);
        expect(dir.listSync(), hasLength(1));
      });
    }
    if (Platform.isWindows) {
      test('persistDanmakuServices keeps bytes when a read is denied', () async {
        final dir = await Directory.systemTemp.createTemp('vela_locked_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/vela_runtime.json');
        final bytes = utf8.encode('{"defaultHwdec":"nvdec"}');
        await file.writeAsBytes(bytes);
        final handle = await file.open(mode: FileMode.append);
        try {
          await handle.lock(FileLock.exclusive, 0, bytes.length);
          await expectLater(file.readAsString(), throwsA(isA<FileSystemException>()));
          await expectLater(save(file), throwsA(isA<FileSystemException>()));
        } finally {
          await handle.close();
        }
        expect(await file.readAsBytes(), bytes);
      });
    }
    for (final present in [false, true]) {
      test('refuses a writer committed after flush, initially present: $present', () async {
        final dir = await Directory.systemTemp.createTemp('vela_cfg_race_');
        addTearDown(() => dir.delete(recursive: true));
        final file = File.fromUri(dir.uri.resolve('vela_runtime.json'));
        if (present) await file.writeAsString('{"other":42}');
        const newer = '{"other":43}';
        late _ServiceTemp temp;
        var commits = 0;
        await IOOverrides.runZoned(() => expectLater(save(file), throwsA(isA<FileSystemException>())),
          createFile: (path) {
            final target = Zone.root.run(() => File(path));
            if (!path.startsWith('${file.path}.') || !path.endsWith('.tmp')) return target;
            return temp = _ServiceTemp(target, 0, 0, null, afterFlush: () async {
              await file.writeAsString(newer, flush: true);
              expect(await file.readAsString(), newer);
              commits++;
            });
          });
        expect(commits, 1);
        expect(temp.writes, 1);
        expect(temp.replacements, 0);
        expect(await file.readAsString(), newer);
        expect(dir.listSync(), hasLength(1));
      });
    }

    for (final scenario in ['busy', 'sharing', 'locked', 'permanent', 'disk', 'changed', 'created', 'removed']) {
      test('service config replacement preserves unrelated data: $scenario', () async {
        final dir = await Directory.systemTemp.createTemp('vela_service_replace_');
        addTearDown(() => dir.delete(recursive: true));
        final file = File.fromUri(dir.uri.resolve('vela_runtime.json'));
        const original = '{"other":42}';
        const newer = '{"other":43,"another":true}';
        if (scenario != 'created') await file.writeAsString(original);
        final code = switch (scenario) { 'sharing' => 32, 'locked' => 33, 'disk' => 112, _ => 5 };
        final retryable = Platform.isWindows && code != 112;
        final recover = retryable && const ['busy', 'sharing', 'locked'].contains(scenario);
        final changed = scenario == 'changed' || scenario == 'created';
        final removed = scenario == 'removed';
        late _ServiceTemp temp;
        var created = 0;
        await IOOverrides.runZoned(() async {
          final pending = save(file);
          if (recover) {
            expect((await pending).path, file.path);
          } else {
            await expectLater(pending, throwsA(isA<FileSystemException>()));
          }
        }, createFile: (path) {
          final target = Zone.root.run(() => File(path));
          if (!path.startsWith('${file.path}.') || !path.endsWith('.tmp')) return target;
          created++;
          return temp = _ServiceTemp(target, code, scenario == 'permanent' ? 2 : 1, () async {
            if (changed) await file.writeAsString(newer);
            if (removed) await file.delete();
          }, afterFlush: scenario == 'created' ? () async {
            await file.writeAsString(newer, flush: true);
          } : null);
        });
        expect(created, 1);
        expect(temp.writes, 1);
        expect(temp.replacements, scenario == 'created' ? 0 : (retryable && !changed && !removed ? 2 : 1));
        expect(dir.listSync(), hasLength(removed ? 0 : 1));
        if (recover) {
          expect(jsonDecode(await file.readAsString()), {
            'other': 42, 'danmuApiEndpoint': 'https://danmu.example.com', 'danmuApiServers': <Object?>[],
          });
        } else if (!removed) {
          expect(await file.readAsString(), changed ? newer : original);
        }
      });
    }

    test('persistDanmakuServices creates only a missing file', () async {
      final dir = await Directory.systemTemp.createTemp('vela_cfg_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/nested/vela_runtime.json');
      await save(file);
      expect(jsonDecode(await file.readAsString()), {
        'danmuApiEndpoint': 'https://danmu.example.com',
        'danmuApiServers': <Object?>[],
      });
      await expectLater(save(File(dir.path)), throwsA(isA<FileSystemException>()));
      expect(await file.exists(), isTrue);
    });

    test('persistDanmakuServices preserves unrelated runtime keys', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2c_cfg_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/vela_runtime.json');
      await file.writeAsString(jsonEncode(<String, Object?>{
        'ajiRuntimeRoot': 'runtime-dir',
        'defaultHwdec': 'nvdec',
      }));

      final servers = DanmakuSourcePreset.parse(<Object?>[
        <String, Object?>{
          'id': 'external-1',
          'name': '自建节点',
          'endpointUrl': 'https://danmu.example.com',
          'enabled': true,
          'type': 'remote',
        },
      ]);
      await VelaRuntimeConfig.persistDanmakuServices(
        filePath: file.path,
        activeEndpoint: 'https://danmu.example.com',
        servers: servers,
      );

      final saved = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(saved['ajiRuntimeRoot'], 'runtime-dir');
      expect(saved['defaultHwdec'], 'nvdec');
      expect(saved['danmuApiEndpoint'], 'https://danmu.example.com');
      final list = saved['danmuApiServers'] as List<dynamic>;
      expect(list, hasLength(1));
      expect((list.single as Map<String, dynamic>)['endpointUrl'], 'https://danmu.example.com');
    });
  });

  group('SidecarProcessLifecycle external HTTPS switch with non-empty launcherPath (P1-1)', () {
    test('uses requireApi:false health check, never spawns local sidecar, and resets state on switch back', () async {
      final dir = await Directory.systemTemp.createTemp('vela_p1_1_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final launcher = File('${dir.path}/start_hidden.vbs')..writeAsStringSync('stub');
      var spawned = 0;
      var failExternal = false;
      final probedUris = <Uri>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:19321',
        launcherPath: launcher.path,
        httpClient: MockClient((request) async {
          probedUris.add(request.url);
          if (request.url.host == 'danmu.example.com') {
            if (failExternal) return http.Response('down', 503);
            // Remote provider omits /api/v2/favorite/list (returns 404) -> valid when requireApi: false
            return http.Response('not found', 404);
          }
          return http.Response('[]', 200);
        }),
        processStarter: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
          spawned++;
          return null;
        },
      );
      addTearDown(client.dispose);

      // Switch to public HTTPS external service while launcherPath is non-empty.
      await client.switchActiveEndpoint('https://danmu.example.com', const []);
      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(client.state, SidecarLifecycleState.external);
      expect(client.isManagedRunning, isFalse);
      expect(spawned, 0);
      expect(probedUris.any((u) => u.host == 'danmu.example.com'), isTrue);

      // If the external service later fails health check, NEVER fall through to spawning local sidecar.
      failExternal = true;
      await client.switchActiveEndpoint('https://danmu2.example.com', const []);
      expect(client.state, SidecarLifecycleState.idle);
      await client.switchActiveEndpoint('https://danmu.example.com', const []);
      expect(await client.ensureSidecarAvailable(), isFalse);
      expect(client.isManagedRunning, isFalse);
      expect(spawned, 0);
    });

    test('production path without injected starters stays remote-only and resets state on switch back', () async {
      final dir = await Directory.systemTemp.createTemp('vela_p1_1_prod_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final launcher = File('${dir.path}/start_hidden.vbs')..writeAsStringSync('stub');
      var failExternal = false;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'https://danmu.example.com',
        launcherPath: launcher.path,
        httpClient: MockClient((request) async {
          if (request.url.host == 'danmu.example.com') {
            return failExternal
                ? http.Response('down', 503)
                : http.Response('not found', 404);
          }
          return http.Response('[]', 200);
        }),
      );
      addTearDown(client.dispose);

      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(client.state, SidecarLifecycleState.external);
      expect(client.isManagedRunning, isFalse);
      expect(client.servers.first.url, 'https://danmu.example.com');

      await client.switchActiveEndpoint('http://127.0.0.1:19321', const []);
      expect(client.state, SidecarLifecycleState.idle);

      failExternal = true;
      await client.switchActiveEndpoint('https://danmu.example.com', const []);
      expect(await client.ensureSidecarAvailable(), isFalse);
      expect(client.lastFailureKind, SidecarFailureKind.timeout);
      expect(client.isManagedRunning, isFalse);
    });
  });
}
