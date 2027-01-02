import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/danmaku_service_store.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';

void main() {
  const local = DanmakuSourcePreset.localSidecar();
  const externalUrl = 'https://danmu.example.com';
  const backupUrl = 'https://backup.example.org';
  const loopbackUrl = 'http://127.0.0.1:9455';

  Directory makeSandbox(String prefix) {
    final dir = Directory.systemTemp.createTempSync(prefix);
    addTearDown(() {
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Ignore transient Windows handle release at teardown.
      }
    });
    return dir;
  }

  List<DanmakuSourcePreset> externalPresetList([
    String url = externalUrl,
    String name = '自建节点',
  ]) => DanmakuSourcePreset.parse(<Object?>[
    <String, Object?>{
      'id': 'external-1',
      'name': name,
      'endpointUrl': url,
      'enabled': true,
      'type': 'remote',
    },
  ]);

  test('RED baseline: overwriting exeDir vela_runtime.json without separate user store loses custom external service', () async {
    final sandbox = makeSandbox('vela_f01_red_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiLauncherPath': 'danmu_api/old_launcher.vbs',
      'animejanaiConfPath': 'profiles/old.conf',
    }));

    await VelaRuntimeConfig.persistDanmakuServices(
      filePath: runtimeFile.path,
      activeEndpoint: externalUrl,
      servers: externalPresetList(),
    );

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiLauncherPath': 'danmu_api/new_launcher.vbs',
      'animejanaiConfPath': 'profiles/new.conf',
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));

    final reloaded = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
    );

    expect(reloaded.userServicesPath, isNull);
    expect(reloaded.danmuApiEndpoint, local.endpointUrl);
    expect(reloaded.danmakuSourcePresets.where((item) => !item.isDefault), isEmpty);
  });

  test('user-scoped danmaku_services.json survives exeDir vela_runtime.json overwrite while shipped paths update', () async {
    final sandbox = makeSandbox('vela_f01_persist_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final userDir = Directory(p.join(sandbox.path, 'user'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));
    final userServicesFile = File(p.join(userDir.path, DanmakuServiceStore.userServicesFileName));

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiLauncherPath': 'danmu_api/old_launcher.vbs',
      'animejanaiConfPath': 'profiles/old.conf',
    }));

    await VelaRuntimeConfig.persistUserDanmakuServices(
      filePath: userServicesFile.path,
      activeEndpoint: externalUrl,
      servers: externalPresetList(),
    );

    // Replace packaged runtime config with newer defaults and paths.
    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiLauncherPath': 'danmu_api/new_launcher.vbs',
      'animejanaiConfPath': 'profiles/new.conf',
      'ajiRuntimeRoot': 'runtime/v2',
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));

    final reloaded = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );

    expect(reloaded.userServicesPath, userServicesFile.path);
    expect(reloaded.danmuApiEndpoint, externalUrl);
    expect(
      reloaded.danmakuSourcePresets.where((item) => !item.isDefault).single.endpointUrl,
      externalUrl,
    );
    expect(reloaded.danmuApiLauncherPath, endsWith('danmu_api/new_launcher.vbs'));
    expect(reloaded.animejanaiConfPath, endsWith('profiles/new.conf'));
    expect(reloaded.ajiRuntimeRoot, 'runtime/v2');

    final envelope = jsonDecode(userServicesFile.readAsStringSync()) as Map<String, Object?>;
    expect(envelope['schemaVersion'], 1);
    final payload = envelope['payload'] as Map<String, Object?>;
    expect(payload.containsKey('danmuApiLauncherPath'), isFalse);
    expect(payload.containsKey('ajiRuntimeRoot'), isFalse);
  });

  test('migrates one-time legacy snapshot into danmaku_services.json, deletes snapshot, and drops package fields', () async {
    final sandbox = makeSandbox('vela_f01_snapshot_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final userDir = Directory(p.join(sandbox.path, 'user'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));
    final userServicesFile = File(p.join(userDir.path, DanmakuServiceStore.userServicesFileName));
    final snapshotFile = File(
      p.join(userDir.path, DanmakuServiceStore.legacyRuntimeSnapshotFileName),
    );

    await snapshotFile.writeAsString(jsonEncode(<String, Object?>{
      'ajiRuntimeRoot': 'legacy-runtime',
      'animejanaiConfPath': 'legacy/animejanai.conf',
      'danmuApiLauncherPath': 'legacy/start_hidden.vbs',
      'defaultHwdec': 'd3d11va',
      'danmuApiEndpoint': '$externalUrl/',
      'danmuApiServers': <Object?>[
        <String, Object?>{
          'id': 'external-1',
          'name': '自建节点',
          'endpointUrl': '$externalUrl/',
          'enabled': true,
          'type': 'remote',
        },
        <String, Object?>{
          'id': 'external-bad',
          'name': '不安全HTTP',
          'endpointUrl': 'http://insecure.example.com',
          'enabled': true,
          'type': 'remote',
        },
        <String, Object?>{
          'id': 'external-loopback',
          'name': '本机自建',
          'endpointUrl': loopbackUrl,
          'enabled': true,
          'type': 'remote',
        },
      ],
    }));

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'ajiRuntimeRoot': 'shipped-v2-runtime',
      'animejanaiConfPath': 'shipped/v2.conf',
      'danmuApiLauncherPath': 'danmu_api/v2_launcher.vbs',
      'defaultHwdec': 'nvdec',
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));

    final firstLoad = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );

    expect(firstLoad.danmuApiEndpoint, externalUrl);
    expect(
      firstLoad.danmakuSourcePresets
          .where((item) => !item.isDefault)
          .map((item) => item.endpointUrl),
      <String>[externalUrl, loopbackUrl],
    );
    expect(firstLoad.ajiRuntimeRoot, 'shipped-v2-runtime');
    expect(firstLoad.danmuApiLauncherPath, endsWith('danmu_api/v2_launcher.vbs'));
    expect(firstLoad.defaultHwdec, 'nvdec');
    expect(userServicesFile.existsSync(), isTrue);
    expect(snapshotFile.existsSync(), isFalse);

    final savedEnvelope = jsonDecode(userServicesFile.readAsStringSync()) as Map<String, Object?>;
    expect(savedEnvelope['schemaVersion'], 1);
    final payload = savedEnvelope['payload'] as Map<String, Object?>;
    expect(payload.keys.toSet(), <String>{'danmuApiEndpoint', 'danmuApiServers'});

    // Second load reads directly from danmaku_services.json.
    final secondLoad = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );
    expect(secondLoad.danmuApiEndpoint, externalUrl);
    expect(
      secondLoad.danmakuSourcePresets.where((item) => !item.isDefault).length,
      2,
    );
  });

  test('existing danmaku_services.json wins over stale legacy snapshot and new shipped defaults', () async {
    final sandbox = makeSandbox('vela_f01_precedence_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final userDir = Directory(p.join(sandbox.path, 'user'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));
    final userServicesFile = File(p.join(userDir.path, DanmakuServiceStore.userServicesFileName));
    final snapshotFile = File(
      p.join(userDir.path, DanmakuServiceStore.legacyRuntimeSnapshotFileName),
    );

    await VelaRuntimeConfig.persistUserDanmakuServices(
      filePath: userServicesFile.path,
      activeEndpoint: externalUrl,
      servers: externalPresetList(externalUrl, '当前用户节点'),
    );
    await snapshotFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': backupUrl,
      'danmuApiServers': <Object?>[
        <String, Object?>{
          'id': 'stale-1',
          'name': '旧暂存节点',
          'endpointUrl': backupUrl,
          'enabled': true,
          'type': 'remote',
        },
      ],
    }));
    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));

    final loaded = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );

    expect(loaded.danmuApiEndpoint, externalUrl);
    expect(
      loaded.danmakuSourcePresets.where((item) => !item.isDefault).single.name,
      '当前用户节点',
    );
    expect(snapshotFile.existsSync(), isFalse);
  });

  test('corrupt snapshot or corrupt user store fails open safely to built-in default', () async {
    final sandbox = makeSandbox('vela_f01_corrupt_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final userDir = Directory(p.join(sandbox.path, 'user'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));
    final userServicesFile = File(p.join(userDir.path, DanmakuServiceStore.userServicesFileName));
    final snapshotFile = File(
      p.join(userDir.path, DanmakuServiceStore.legacyRuntimeSnapshotFileName),
    );

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));

    // Corrupt legacy snapshot is cleaned up and falls back to default.
    await snapshotFile.writeAsString('{broken json');
    final afterCorruptSnapshot = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );
    expect(afterCorruptSnapshot.danmuApiEndpoint, local.endpointUrl);
    expect(afterCorruptSnapshot.danmakuSourcePresets.single, local);
    expect(snapshotFile.existsSync(), isFalse);

    // Corrupt user services file falls back to built-in without being overwritten by snapshot.
    await userServicesFile.writeAsString('{corrupt user');
    await snapshotFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': backupUrl,
      'danmuApiServers': <Object?>[],
    }));
    final afterCorruptUser = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );
    expect(afterCorruptUser.danmuApiEndpoint, local.endpointUrl);
    expect(userServicesFile.readAsStringSync(), '{corrupt user');
    expect(snapshotFile.existsSync(), isTrue);
  });

  test('pure default runtime config causes zero disk writes while custom runtime config auto-migrates and filters non-HTTPS', () async {
    final sandbox = makeSandbox('vela_f01_default_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final userDir = Directory(p.join(sandbox.path, 'user'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));
    final userServicesFile = File(p.join(userDir.path, DanmakuServiceStore.userServicesFileName));

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));
    final defaultLoaded = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );
    expect(defaultLoaded.danmuApiEndpoint, local.endpointUrl);
    expect(userServicesFile.existsSync(), isFalse);

    // Custom runtime config migrates automatically; invalid non-HTTPS URLs are dropped.
    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': 'http://insecure.example.com',
      'danmuApiServers': <Object?>[
        'http://insecure.example.com|Insecure',
        '$externalUrl|Secure',
      ],
    }));
    final migrated = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );
    expect(migrated.danmuApiEndpoint, local.endpointUrl);
    expect(
      migrated.danmakuSourcePresets.where((item) => !item.isDefault).single.endpointUrl,
      externalUrl,
    );
    expect(userServicesFile.existsSync(), isTrue);
  });

  test('installer NSIS script snapshots non-reparse vela_runtime.json before File /r without altering guards', () {
    final nsi = File('../../packaging/vela_installer.nsi').readAsStringSync();
    final secStart = nsi.indexOf('Section "Vela" SecInstall');
    final fileCopyIndex = nsi.indexOf(r'File /r "${PAYLOAD_DIR}\*"', secStart);
    expect(secStart, greaterThanOrEqualTo(0));
    expect(fileCopyIndex, greaterThan(secStart));

    final preCopyBlock = nsi.substring(secStart, fileCopyIndex);
    expect(preCopyBlock, contains('Call CheckUpdateTarget'));
    expect(preCopyBlock, contains('Call CheckOwnedDirectory'));
    expect(
      preCopyBlock,
      contains(r'GetFileAttributesW(w "$INSTDIR\vela_runtime.json")'),
    );
    expect(preCopyBlock, contains(r'IntOp $7 $7 & 0x410'));
    expect(
      preCopyBlock,
      contains(r'${AndIfNot} ${FileExists} "$LOCALAPPDATA\Vela\danmaku_services.json"'),
    );
    expect(
      preCopyBlock,
      contains(r'${AndIfNot} ${FileExists} "$LOCALAPPDATA\Vela\danmaku_services_legacy_runtime.json"'),
    );
    expect(
      preCopyBlock,
      contains(r'CopyFiles /SILENT /FILESONLY "$INSTDIR\vela_runtime.json" "$LOCALAPPDATA\Vela\danmaku_services_legacy_runtime.json"'),
    );
    expect(preCopyBlock.trimRight(), endsWith('ClearErrors'));
  });

  test('D-02 preserves same-host different-case paths in danmuServers and across reload while deduplicating scheme/host/slash', () async {
    final sandbox = makeSandbox('vela_d02_persist_');
    final appDir = Directory(p.join(sandbox.path, 'app'))..createSync();
    final userDir = Directory(p.join(sandbox.path, 'user'))..createSync();
    final exePath = p.join(appDir.path, 'vela_desktop.exe');
    final runtimeFile = File(p.join(appDir.path, 'vela_runtime.json'));
    final userServicesFile = File(
      p.join(userDir.path, DanmakuServiceStore.userServicesFileName),
    );
    const serviceUpper = 'https://danmu.example.com/ServiceA';
    const serviceLower = 'https://danmu.example.com/servicea';

    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': local.endpointUrl,
      'danmuApiServers': <Object?>[],
    }));

    final servers = DanmakuSourcePreset.parse(<Object?>[
      <String, Object?>{
        'id': 'external-1',
        'name': '大写路径',
        'endpointUrl': serviceUpper,
        'enabled': true,
        'type': 'remote',
      },
      <String, Object?>{
        'id': 'external-2',
        'name': '重复大写',
        'endpointUrl': 'HTTPS://DANMU.EXAMPLE.COM/ServiceA/',
        'enabled': true,
        'type': 'remote',
      },
      <String, Object?>{
        'id': 'external-3',
        'name': '小写路径',
        'endpointUrl': serviceLower,
        'enabled': true,
        'type': 'remote',
      },
    ]);

    await VelaRuntimeConfig.persistUserDanmakuServices(
      filePath: userServicesFile.path,
      activeEndpoint: serviceUpper,
      servers: servers,
    );

    final reloaded = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );

    expect(reloaded.danmuApiEndpoint, serviceUpper);
    expect(
      reloaded.danmakuSourcePresets
          .where((item) => !item.isDefault)
          .map((item) => item.endpointUrl),
      <String>[serviceUpper, serviceLower],
    );
    expect(
      reloaded.danmuServers.map((s) => s.url),
      <String>[serviceUpper, serviceLower],
    );
    // When built-in sidecar is active, all three distinct canonical URLs remain in danmuServers.
    await VelaRuntimeConfig.persistUserDanmakuServices(
      filePath: userServicesFile.path,
      activeEndpoint: local.endpointUrl,
      servers: servers,
    );
    final withLocalActive = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: userServicesFile.path,
    );
    expect(
      withLocalActive.danmuServers.map((s) => s.url),
      <String>[local.endpointUrl, serviceUpper, serviceLower],
    );

    // Direct danmuServers deduplication honors canonical URI key even on raw presets.
    expect(
      VelaRuntimeConfig.canonicalDanmakuEndpointKey(
        'HTTPS://DANMU.EXAMPLE.COM/ServiceA/',
      ),
      serviceUpper,
    );
    expect(
      VelaRuntimeConfig.canonicalDanmakuEndpointKey(serviceUpper),
      isNot(VelaRuntimeConfig.canonicalDanmakuEndpointKey(serviceLower)),
    );
    expect(
      VelaRuntimeConfig.canonicalDanmakuEndpointKey(r'foo\Bar/'),
      'foo/Bar',
    );
    expect(
      VelaRuntimeConfig.canonicalDanmakuEndpointKey('http://[::1]:9321/ServiceA/'),
      'http://[::1]:9321/ServiceA',
    );

    // Built-in endpoint comparison with scheme/host case or trailing slash writes nothing.
    final defaultUserFile = File(p.join(userDir.path, 'default_services.json'));
    await runtimeFile.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': 'HTTP://127.0.0.1:9321/87654321/',
      'danmuApiServers': <Object?>[],
    }));
    final defaultLoaded = VelaRuntimeConfig.load(
      resolvedExecutable: exePath,
      workingDirectory: appDir.path,
      userServicesPath: defaultUserFile.path,
    );
    expect(defaultLoaded.danmuApiEndpoint, local.endpointUrl);
    expect(defaultUserFile.existsSync(), isFalse);
  });
}
