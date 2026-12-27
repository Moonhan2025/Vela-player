import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  const key = 'RATE_LIMIT_MAX_REQUESTS';
  for (final config in [
    'default',
    'source',
    'explicit',
    'parent',
    'root',
    'invalid',
    'unreadable',
  ]) {
    test('managed limit respects $config', () async {
      final dir = await Directory.systemTemp.createTemp('vela_managed_limit');
      addTearDown(() => dir.delete(recursive: true));
      final launcher = await File(p.join(dir.path, 'start.ps1')).create();
      await File(p.join(dir.path, 'server.js')).create();
      final configFile = File(p.join(dir.path, 'config', '.env'));
      await configFile.parent.create();
      switch (config) {
        case 'source':
          await configFile.writeAsString('SOURCE_ORDER=custom\r\n# $key=3');
        case 'explicit':
          await configFile.writeAsString(
            '\uFEFF export rate_limit_max_requests = 3',
          );
        case 'root':
          await File(p.join(dir.path, '.env')).writeAsString('$key=7');
        case 'invalid':
          await configFile.writeAsBytes([255]);
        case 'unreadable':
          await Directory(configFile.path).create();
      }
      Map<String, String>? child;
      final client = DanmuApiSidecarClient(
        parentEnvironmentOverride: {if (config == 'parent') key: '9'},
        baseEndpoint: 'http://127.0.0.1:9321',
        launcherPath: launcher.path,
        httpClient: MockClient((_) async => http.Response('', 503)),
        portOccupied: (_, _) async => false,
        probePort: () async => false,
        processStarter:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
            }) async {
              expect(includeParentEnvironment, isTrue);
              child = environment;
              return null;
            },
      );
      addTearDown(client.dispose);
      await client.ensureSidecarAvailable();
      expect(child, isNotNull);
      expect(child![key], ['default', 'source'].contains(config) ? '12' : null);
      if (config == 'source') {
        expect(child!.containsKey('SOURCE_ORDER'), isFalse);
      }
      if (config == 'explicit') expect(child!['SOURCE_ORDER'], isNotEmpty);
    });
  }
}
