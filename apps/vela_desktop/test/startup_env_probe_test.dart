import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('classifyStartupEnvironment', () {
    test('blocks when the Vulkan loader is missing', () {
      expect(
        classifyStartupEnvironment(
          libmpvPresent: true,
          vulkanLoaderFound: false,
          icdCount: 0,
          instanceCreated: false,
          physicalDeviceCount: 0,
        ),
        StartupStatus.vulkanLoaderMissing,
      );
    });

    test('blocks when the loader exists but no ICD is registered', () {
      expect(
        classifyStartupEnvironment(
          libmpvPresent: true,
          vulkanLoaderFound: true,
          icdCount: 0,
          instanceCreated: false,
          physicalDeviceCount: 0,
        ),
        StartupStatus.vulkanDriverMissing,
      );
    });

    test('an empty Khronos registry is not a failure when a device exists', () {
      // Measured on a working RTX 4070 SUPER machine: icds=0, devices=1.
      expect(
        classifyStartupEnvironment(
          libmpvPresent: true,
          vulkanLoaderFound: true,
          icdCount: 0,
          instanceCreated: true,
          physicalDeviceCount: 1,
        ),
        StartupStatus.ready,
      );
      expect(
        classifyStartupEnvironment(
          libmpvPresent: false,
          vulkanLoaderFound: true,
          icdCount: 0,
          instanceCreated: true,
          physicalDeviceCount: 1,
        ),
        StartupStatus.libmpvMissing,
      );
    });

    test('blocks when vkCreateInstance failed', () {
      expect(
        classifyStartupEnvironment(
          libmpvPresent: true,
          vulkanLoaderFound: true,
          icdCount: 2,
          instanceCreated: false,
          physicalDeviceCount: 0,
        ),
        StartupStatus.vulkanInstanceFailed,
      );
    });

    test('blocks when the instance has zero physical devices', () {
      expect(
        classifyStartupEnvironment(
          libmpvPresent: true,
          vulkanLoaderFound: true,
          icdCount: 1,
          instanceCreated: true,
          physicalDeviceCount: 0,
        ),
        StartupStatus.vulkanNoDevice,
      );
    });

    test('blocks when libmpv-2.dll is absent even with working Vulkan', () {
      expect(
        classifyStartupEnvironment(
          libmpvPresent: false,
          vulkanLoaderFound: true,
          icdCount: 1,
          instanceCreated: true,
          physicalDeviceCount: 1,
        ),
        StartupStatus.libmpvMissing,
      );
    });

    test('only the fully healthy environment is ready', () {
      expect(
        classifyStartupEnvironment(
          libmpvPresent: true,
          vulkanLoaderFound: true,
          icdCount: 1,
          instanceCreated: true,
          physicalDeviceCount: 2,
        ),
        StartupStatus.ready,
      );
    });
  });

  group('detectVirtualDisplayAdapters', () {
    test('flags Oray, Sunlogin, 向日葵, Bigmax and IDD adapters', () {
      final adapters = <GpuAdapterInfo>[
        _adapter('Oray Virtual Display'),
        _adapter('NVIDIA GeForce RTX 4070 SUPER'),
        _adapter('Sunlogin Virtual Display'),
        _adapter('向日葵虚拟显示器'),
        _adapter('Bigmax Virtual Monitor'),
        _adapter('IDDDriver Device'),
      ];

      final detected = detectVirtualDisplayAdapters(adapters);

      expect(detected.map((adapter) => adapter.description), <String>[
        'Oray Virtual Display',
        'Sunlogin Virtual Display',
        '向日葵虚拟显示器',
        'Bigmax Virtual Monitor',
        'IDDDriver Device',
      ]);
    });

    test('matches a virtual driver embedded in deviceIdString', () {
      final adapters = <GpuAdapterInfo>[
        _adapter('通用显示适配器', deviceIdString: r'ROOT\DISPLAY\IDDDRIVER\0000'),
      ];

      expect(detectVirtualDisplayAdapters(adapters), hasLength(1));
    });

    test('keeps ordinary hardware GPUs out of the list', () {
      final adapters = <GpuAdapterInfo>[
        _adapter('NVIDIA GeForce RTX 4070 SUPER'),
        _adapter('Intel(R) UHD Graphics 630'),
        _adapter('AMD Radeon RX 7800 XT'),
      ];

      expect(detectVirtualDisplayAdapters(adapters), isEmpty);
      expect(detectVirtualDisplayAdapters(const <GpuAdapterInfo>[]), isEmpty);
    });
  });

  group('startupCopyFor', () {
    test('every failure state has an actionable Chinese message', () {
      for (final status in StartupStatus.values) {
        final copy = startupCopyFor(status);
        expect(copy.title, isNotEmpty, reason: '$status');
        expect(copy.detail, isNotEmpty, reason: '$status');
        expect(
          copy.title,
          matches(RegExp(r'[\u4e00-\u9fa5]')),
          reason: '$status must be localized',
        );
        if (status != StartupStatus.ready) {
          expect(copy.hints, isNotEmpty, reason: '$status');
        }
      }
    });

    test('Vulkan loader advice points at GPU drivers, not DLL copying', () {
      final copy = startupCopyFor(StartupStatus.vulkanLoaderMissing);
      expect(copy.title, contains('Vulkan'));
      expect(copy.hints.join(' '), contains('显卡驱动'));
    });
  });

  group('StartupEnvironmentSnapshot.fromNative', () {
    test('parses OS/GPU/Vulkan payload into a ready snapshot', () {
      final snapshot = StartupEnvironmentSnapshot.fromNative(
        _healthyPayload(),
        libmpvPath: r'C:\Vela\libmpv-2.dll',
        libmpvBytes: 42 * 1024 * 1024,
      );

      expect(snapshot.status, StartupStatus.ready);
      expect(snapshot.ready, isTrue);
      expect(snapshot.os.build, 26100);
      expect(snapshot.os.ubr, 2314);
      expect(snapshot.os.label, contains('Windows 11'));
      expect(snapshot.os.label, contains('24H2'));
      expect(snapshot.gpuAdapters, hasLength(1));
      expect(snapshot.gpuAdapters.single.description, 'NVIDIA GeForce RTX 4070');
      expect(snapshot.gpuAdapters.single.driverVersion, '32.0.15.6109');
      expect(snapshot.vulkan.loaderFound, isTrue);
      expect(snapshot.vulkan.loaderApiVersion, '1.3.280');
      expect(snapshot.vulkan.icds.single.label, 'nvoglv64.json');
      expect(snapshot.vulkan.physicalDeviceCount, 2);
      expect(snapshot.libmpvBytes, 44040192);
    });

    test('0 physical devices maps to vulkanNoDevice', () {
      final payload = _healthyPayload();
      (payload['vulkan']! as Map<String, Object?>)['physicalDeviceCount'] = 0;
      final snapshot = StartupEnvironmentSnapshot.fromNative(payload);
      expect(snapshot.status, StartupStatus.vulkanNoDevice);
      expect(snapshot.copy.title, contains('未发现可用显卡'));
    });

    test('missing vulkan payload never pretends to be ready', () {
      final snapshot = StartupEnvironmentSnapshot.fromNative(
        <Object?, Object?>{'os': <Object?, Object?>{'build': 19045}},
      );
      expect(snapshot.status, StartupStatus.probeFailed);
      expect(snapshot.detail, contains('未返回 Vulkan 结果'));
    });
  });

  group('StartupEnvironmentSnapshot virtual display hints', () {
    test('appends a non-blocking hint behind Vulkan failures', () {
      for (final status in <StartupStatus>[
        StartupStatus.vulkanDriverMissing,
        StartupStatus.vulkanInstanceFailed,
        StartupStatus.vulkanNoDevice,
      ]) {
        final hints = _snapshot(
          status: status,
          adapters: <GpuAdapterInfo>[
            _adapter('NVIDIA GeForce RTX 4070 SUPER'),
            _adapter('Oray Virtual Display'),
          ],
        ).hints;

        expect(
          hints.length,
          startupCopyFor(status).hints.length + 1,
          reason: '$status',
        );
        expect(hints.last, contains('检测到疑似虚拟显示适配器'));
        expect(hints.last, contains('Oray Virtual Display'));
        expect(hints.last, contains('VK_ERROR_OUT_OF_DEVICE_MEMORY'));
        expect(hints.last, contains('禁用该显示设备后重启'));
      }
    });

    test('keeps the probe result line when appending the hint', () {
      final hints = _snapshot(
        status: StartupStatus.vulkanInstanceFailed,
        adapters: <GpuAdapterInfo>[_adapter('Sunlogin Virtual Display')],
        vulkan: const VulkanProbeResult(
          vkResult: -2,
          vkResultName: 'VK_ERROR_OUT_OF_DEVICE_MEMORY',
        ),
      ).hints;

      expect(hints.first, contains('VK_ERROR_OUT_OF_DEVICE_MEMORY (-2)'));
      expect(hints.last, contains('Sunlogin Virtual Display'));
    });

    test('does not append the hint for ready or non-Vulkan statuses', () {
      for (final status in <StartupStatus>[
        StartupStatus.ready,
        StartupStatus.libmpvMissing,
        StartupStatus.vulkanLoaderMissing,
      ]) {
        final hints = _snapshot(
          status: status,
          adapters: <GpuAdapterInfo>[_adapter('Oray Virtual Display')],
        ).hints;

        expect(hints, startupCopyFor(status).hints, reason: '$status');
      }
    });

    test('does not append the hint when no virtual adapter is present', () {
      final hints = _snapshot(
        status: StartupStatus.vulkanNoDevice,
        adapters: <GpuAdapterInfo>[
          _adapter('NVIDIA GeForce RTX 4070 SUPER'),
          _adapter('Intel(R) UHD Graphics 630'),
        ],
      ).hints;

      expect(hints, startupCopyFor(StartupStatus.vulkanNoDevice).hints);
      expect(hints.join(' '), isNot(contains('虚拟显示')));
    });
  });

  group('StartupEnvironmentProbe', () {
    const channel = MethodChannel(velaStartupChannelName);

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('a missing native channel becomes an explicit bridge failure', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);

      final snapshot = await const StartupEnvironmentProbe().probe();

      expect(snapshot.status, StartupStatus.nativeBridgeUnavailable);
      expect(snapshot.ready, isFalse);
      expect(snapshot.nativeError, contains(velaStartupChannelName));
    });

    test('native results are merged with the resolved libmpv path', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        expect(call.method, velaStartupProbeMethod);
        return _healthyPayload();
      });

      final snapshot = await const StartupEnvironmentProbe().probe();

      expect(snapshot.status, StartupStatus.libmpvMissing);
      expect(snapshot.libmpvPath, isNull);
    });

    test('uses only DLL metadata until diagnostics requests one cached hash', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async => _healthyPayload());
      final dir = await Directory.systemTemp.createTemp('vela_lazy_hash_');
      addTearDown(() => dir.delete(recursive: true));
      final dll = await File(p.join(dir.path, 'libmpv-2.dll')).writeAsString('abc');
      final config = VelaRuntimeConfig(
        ajiRuntimeRoot: dir.path,
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: '',
        danmuApiLauncherPath: '',
      );

      const probe = StartupEnvironmentProbe();
      final snapshot = await probe.probe(runtimeConfig: config);
      expect(snapshot.libmpvBytes, 3);
      // Change the contents without changing the size after pre-flight.
      await dll.writeAsString('xyz');
      final expected = await StartupDiagnosticsSummary.hashFile(dll.path);
      final first = StartupDiagnosticsSummary.libmpvHashFor(snapshot);
      final laterSnapshot = await probe.probe(runtimeConfig: config);
      expect(StartupDiagnosticsSummary.libmpvHashFor(laterSnapshot), same(first));
      expect(await first, expected);

      await dll.delete();
      expect(StartupDiagnosticsSummary.libmpvHashFor(laterSnapshot), same(first));
      final summary = await StartupDiagnosticsSummary.buildFor(laterSnapshot);
      expect(summary, contains('sha256=$expected'));
    });

    test('a null payload is a probe failure rather than a crash', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);

      final snapshot = await const StartupEnvironmentProbe().probe();

      expect(snapshot.status, StartupStatus.probeFailed);
      expect(snapshot.nativeError, contains('空结果'));
    });

    test('a platform error is captured as a probe failure', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'PROBE_CRASH', message: 'boom');
      });

      final snapshot = await const StartupEnvironmentProbe().probe();

      expect(snapshot.status, StartupStatus.probeFailed);
      expect(snapshot.nativeError, contains('PROBE_CRASH'));
    });
  });

  group('StartupDiagnosticsSummary.redact', () {
    test('strips sidecar AliID values and partial identifiers', () {
      final summary = StartupDiagnosticsSummary.redact(
        '[out] [renren] AliID 初始化完成: sampleIdentifier\n'
        '[out] [renren] AliID 计数增加: 1/31 (当前ID: ...tail99)\n'
        'AJI = disabled=1',
      );
      expect(summary, isNot(contains('sampleIdentifier')));
      expect(summary, isNot(contains('tail99')));
      expect(summary, contains('disabled=1'));
    });

    test('removes whole Cookie headers and sidecar query and fragment data', () {
      final out = StartupDiagnosticsSummary.redact(
        'Request Cookie: sid=firstPrivate; pref=secondPrivate; x=thirdPrivate\r\n'
        'ok=1 http://127.0.0.1:9321/api?x=fourthPrivate&sid=other#anchor\n'
        'localhost:9321/search?name=fifthPrivate\n'
        'http://[::1]:9321#sixthPrivate\n'
        'http://localhost:9321/api?token=x&other=seventhPrivate\n'
        'Set-Cookie: x=lastPrivate; path=/; HttpOnly\n'
        'ok=2',
      );
      expect(out, isNot(contains('Private')));
      expect(out, isNot(contains('anchor')));
      expect(out, contains('ok=1 http://127.0.0.1:9321/api'));
      expect(out, contains('localhost:9321/search'));
      expect(out, contains('ok=2'));
    });

    test('masks Basic and short bearer credentials including padding', () {
      final out = StartupDiagnosticsSummary.redact(
        'Authorization: BASIC dXNlcjpwYXNzMQ==\n'
        'proxy-authorization: basic\tdTpw\n'
        'Authorization: Bearer abc~12\n'
        'Basic a+b/c=',
      );
      for (final secret in ['dXNlcjpwYXNzMQ==', 'dTpw', 'abc~12', 'a+b/c=']) {
        expect(out, isNot(contains(secret)));
      }
      expect(out, contains('<redacted>'));
    });

    test('strips drive-letter paths from inline log lines', () {
      const line =
          r'[12:00:01.500] libmpv="C:\Users\alice\Vela\libmpv-2.dll" ok=1';
      final out = StartupDiagnosticsSummary.redact(line);
      expect(out, isNot(contains('alice')));
      expect(out, isNot(contains(r'C:\')));
      expect(out, contains('<path>'));
      expect(out, contains('[12:00:01.500]'));
      expect(out, contains('ok=1'));
    });

    test('strips forward-slash drive paths and UNC shares', () {
      final out = StartupDiagnosticsSummary.redact(
        'runtime=D:/Games/Vela/libmpv-2.dll share=\\\\nas-01\\anime\\ep01.mkv',
      );
      expect(out, isNot(contains('D:/')));
      expect(out, isNot(contains('nas-01')));
      expect(out, contains('<path>'));
      expect(out, contains('<unc-path>'));
    });

    test('masks tokens, cookies and bearer headers', () {
      final out = StartupDiagnosticsSummary.redact(
        'token=abc123SECRET cookie=sessionid987 '
        'Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.access '
        'access_token: "quoted-secret"',
      );
      expect(out, isNot(contains('abc123SECRET')));
      expect(out, isNot(contains('sessionid987')));
      expect(out, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
      expect(out, isNot(contains('quoted-secret')));
      expect(out, contains('token=<redacted>'));
      expect(out, contains('Bearer <redacted>'));
    });

    test('masks proxy endpoints but keeps the local sidecar readable', () {
      final out = StartupDiagnosticsSummary.redact(
        'proxy=http://user:pass@10.0.0.8:7890 '
        'socks=socks5://127.0.0.1:1080 '
        'sidecar=http://127.0.0.1:9321/87654321',
      );
      expect(out, isNot(contains('10.0.0.8')));
      expect(out, isNot(contains('user:pass')));
      expect(out, isNot(contains('7890')));
      expect(out, contains('http://127.0.0.1:9321/87654321'));
      expect(out, contains('<url>'));
    });

    test('strips POSIX home directories, absolute temp paths and e-mails', () {
      final out = StartupDiagnosticsSummary.redact(
        'log=/home/bob/.cache/vela.log tmp=/tmp/vela_planb.log '
        'mail=bob@example.com',
      );
      expect(out, isNot(contains('bob')));
      expect(out, isNot(contains('/tmp/vela_planb.log')));
      expect(out, contains('/home/<user>'));
      expect(out, contains('<path>'));

      final mail = StartupDiagnosticsSummary.redact(
        'reporter=Moonhan2025@users.noreply.github.com',
      );
      expect(mail, isNot(contains('Moonhan2025@')));
      expect(mail, contains('<email>'));
    });

    test('keeps ordinary diagnostic lines intact', () {
      const line =
          '[12:00:02.100] vulkan-probe: icds=2 created=1 devices=2 elapsed=41ms';
      expect(StartupDiagnosticsSummary.redact(line), line);
    });
  });

  group('StartupDiagnosticsSummary.compose', () {
    test('contains version, OS, GPU, Vulkan, libmpv and both log tails', () {
      final snapshot = StartupEnvironmentSnapshot.fromNative(
        _healthyPayload(),
        libmpvPath: r'C:\Vela\libmpv-2.dll',
        libmpvBytes: 42 * 1024 * 1024,
      );
      final text = StartupDiagnosticsSummary.compose(
        snapshot: snapshot,
        appVersion: '9.9.9-test',
        libmpvHash: 'deadbeefcafe',
        planBLogTail: '[12:00:00.001] window create client=1280x720',
        danmuApiLogTail: '[12:00:01.000] sidecar listening',
        generatedAt: DateTime.utc(2026, 11, 29, 8, 30),
      );

      expect(text, contains('9.9.9-test'));
      expect(text, contains('Windows 11'));
      expect(text, contains('build 26100.2314'));
      expect(text, contains('NVIDIA GeForce RTX 4070'));
      expect(text, contains('32.0.15.6109'));
      expect(text, contains('nvoglv64.json'));
      expect(text, contains('VK_SUCCESS (0)'));
      expect(text, contains('42.0 MB'));
      expect(text, contains('sha256=deadbeefcafe'));
      expect(text, contains('vela_planb.log'));
      expect(text, contains('vela_danmu_api.log'));
      expect(text, contains('window create client=1280x720'));
      expect(text, contains('sidecar listening'));
    });

    test('redacted summary carries no drive paths or user names', () {
      final snapshot = StartupEnvironmentSnapshot.fromNative(
        _healthyPayload(),
        libmpvPath: r'C:\Users\alice\Vela\libmpv-2.dll',
      );
      final text = StartupDiagnosticsSummary.redact(
        StartupDiagnosticsSummary.compose(
          snapshot: snapshot,
          planBLogTail: r'[12:00:00.001] gpu="C:\Users\alice\Vela\log.txt"',
        ),
      );
      expect(text, isNot(contains('alice')));
      expect(text, isNot(contains(r'C:\')));
      expect(text, contains('<path>'));
      expect(text, contains('libmpv-2.dll: 存在'));
    });

    test(
      'includes dynamically computed official manifest unresolved license count without drive letters or <DATA_DIR>',
      () async {
        final manifest = EnhancementManifest.official;
        final expectedVerified =
            manifest.components.where((c) => c.isVerified).length;
        final expectedUnresolved =
            manifest.components.where((c) => c.license == 'unresolved').length;

        final summary = await StartupDiagnosticsSummary.buildFor(
          StartupEnvironmentSnapshot.fromNative(_healthyPayload()),
        );
        expect(
          summary,
          contains(
            '官方清单: AnimeJaNai ${EnhancementManifest.upstreamVersion} · '
            '${manifest.components.length} 组件 · '
            '摘要 $expectedVerified/${manifest.components.length} verified · '
            'license: overlay GPL-2.0 · '
            '$expectedUnresolved 项 unresolved',
          ),
        );
        expect(summary, isNot(contains('<DATA_DIR>')));
        expect(summary, isNot(matches(RegExp(r'[A-Za-z]:\\'))));

        final customManifest = EnhancementManifest(
          components: <EnhancementComponent>[
            manifest.components.first,
          ],
        );
        final customText = StartupDiagnosticsSummary.compose(
          snapshot: StartupEnvironmentSnapshot.fromNative(_healthyPayload()),
          enhancementManifest: customManifest,
          generatedAt: DateTime.utc(2026, 12, 2, 11, 0),
        );
        expect(customText, contains('1/1 verified'));
        expect(customText, contains('0 项 unresolved'));
      },
    );
  });

  group('StartupDiagnosticsSummary.compose virtual display line', () {
    test('adds the virtual display line right after the GPU line', () {
      final text = StartupDiagnosticsSummary.compose(
        snapshot: _snapshot(
          status: StartupStatus.vulkanNoDevice,
          adapters: <GpuAdapterInfo>[
            _adapter('Oray Virtual Display'),
            _adapter('NVIDIA GeForce RTX 4070 SUPER'),
          ],
        ),
        appVersion: '9.9.9-test',
        generatedAt: DateTime.utc(2026, 11, 29, 8, 30),
      );

      expect(text, contains('虚拟显示驱动: 疑似 Oray Virtual Display（可能占用 Vulkan 显存）'));
      expect(text.indexOf('GPU:'), lessThan(text.indexOf('虚拟显示驱动: 疑似')));
      expect(
        text.indexOf('虚拟显示驱动: 疑似'),
        lessThan(text.indexOf('libmpv-2.dll:')),
      );
    });

    test('omits the virtual display line for hardware-only adapters', () {
      final text = StartupDiagnosticsSummary.compose(
        snapshot: StartupEnvironmentSnapshot.fromNative(_healthyPayload()),
        appVersion: '9.9.9-test',
        generatedAt: DateTime.utc(2026, 11, 29, 8, 30),
      );

      expect(text, isNot(contains('虚拟显示驱动')));
    });
  });

  group('StartupDiagnosticsSummary.readLogTail', () {
    test('reads only the requested tail and handles missing files', () {
      final dir = Directory.systemTemp.createTempSync('vela_m3_tail_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {
          // Best effort cleanup of the test scratch directory.
        }
      });
      final log = File(p.join(dir.path, 'vela_planb.log'))
        ..writeAsStringSync(
          List<String>.generate(80, (i) => 'line-$i').join('\n'),
        );

      final tail = StartupDiagnosticsSummary.readLogTail(log.path, maxLines: 5);
      expect(tail, contains('line-79'));
      expect(tail, contains('line-75'));
      expect(tail, isNot(contains('line-74')));
      expect(tail.split('\n'), hasLength(5));

      final missing =
          StartupDiagnosticsSummary.readLogTail(p.join(dir.path, 'nope.log'));
      expect(missing, isEmpty);
    });
  });

  group('StartupDiagnosticsSummary.hashFile', () {
    test('hashes an existing file and returns empty for a missing one', () async {
      final dir = Directory.systemTemp.createTempSync('vela_m3_hash_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {
          // Best effort cleanup of the test scratch directory.
        }
      });
      final file = File(p.join(dir.path, 'libmpv-2.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x00, 0x00]);

      final digest = await StartupDiagnosticsSummary.hashFile(file.path);
      expect(digest, hasLength(64));
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(digest), isTrue);

      final missing = await StartupDiagnosticsSummary.hashFile(
        p.join(dir.path, 'missing.dll'),
      );
      expect(missing, isEmpty);
    });
  });

  group('VelaRuntimeConfig.resolveLibmpvPath', () {
    test('finds libmpv-2.dll under the configured runtime root', () {
      final dir = Directory.systemTemp.createTempSync('vela_m3_libmpv_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {
          // Best effort cleanup of the test scratch directory.
        }
      });
      final libmpv = File(p.join(dir.path, 'libmpv-2.dll'))
        ..writeAsBytesSync(<int>[0, 1, 2, 3]);

      final config = VelaRuntimeConfig(
        ajiRuntimeRoot: dir.path,
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: '',
        danmuApiLauncherPath: '',
      );

      expect(config.resolveLibmpvPath(), isNotNull);
      expect(config.resolveLibmpvPath(), contains(libmpv.path.split(p.separator).last));
    });
  });
}

StartupEnvironmentSnapshot _snapshot({
  required StartupStatus status,
  List<GpuAdapterInfo> adapters = const <GpuAdapterInfo>[],
  VulkanProbeResult vulkan = const VulkanProbeResult(),
}) {
  return StartupEnvironmentSnapshot(
    status: status,
    vulkan: vulkan,
    gpuAdapters: adapters,
  );
}

GpuAdapterInfo _adapter(String description, {String deviceIdString = ''}) {
  return GpuAdapterInfo(
    description: description,
    vendorId: 0x1414,
    deviceId: 0x008C,
    deviceIdString: deviceIdString,
    driverVersion: '10.0.26100.1',
    driverDate: '2026-01-01',
    active: false,
  );
}

Map<String, Object?> _healthyPayload() {
  return <String, Object?>{
    'os': <String, Object?>{
      'productName': 'Windows 10 Pro',
      'displayVersion': '24H2',
      'major': 10,
      'minor': 0,
      'build': 26100,
      'ubr': 2314,
      'architecture': 'x64',
    },
    'gpuAdapters': <Object?>[
      <String, Object?>{
        'description': 'NVIDIA GeForce RTX 4070',
        'deviceIdString': r'PCI\VEN_10DE&DEV_2786',
        'vendorId': 0x10DE,
        'deviceId': 0x2786,
        'driverVersion': '32.0.15.6109',
        'driverDate': '2026-04-01',
        'active': true,
      },
    ],
    'vulkan': <String, Object?>{
      'loaderFound': true,
      'loaderPath': r'C:\Windows\System32\vulkan-1.dll',
      'loaderApiVersion': '1.3.280',
      'icds': <Object?>[
        <String, Object?>{
          'name': 'nvoglv64.json',
          'jsonPath': r'C:\Windows\System32\nvoglv64.json',
        },
      ],
      'instanceCreated': true,
      'vkResult': 0,
      'vkResultValid': true,
      'vkResultName': 'VK_SUCCESS',
      'deviceEnumerationOk': true,
      'physicalDeviceCount': 2,
      'error': '',
      'elapsedMs': 41,
    },
  };
}
