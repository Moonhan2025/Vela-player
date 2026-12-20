import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';

void main() {
  group('WindowsProxyResolver precedence', () {
    test('explicit override beats env and registry', () async {
      final resolver = WindowsProxyResolver(
        environment: <String, String>{
          'HTTPS_PROXY': 'http://127.0.0.1:8888',
        },
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: '127.0.0.1:9999',
        ),
      );

      final resolved = await resolver.resolve(
        proxyOverride: 'https://proxy.example.test:8443',
      );

      expect(resolved.source, ProxyResolutionSource.override);
      expect(resolved.diagnosticMode, DiagnosticProxyMode.custom);
      expect(resolved.hasError, isFalse);
      expect(resolved.proxyUri?.host, 'proxy.example.test');
      expect(resolved.proxyUri?.port, 8443);
      expect(resolved.displayLabel, isNot(contains('secret')));
      expect(resolved.displayLabel, isNot(contains('user')));
      expect(
        resolved.findProxyString(Uri.parse('https://github.com/a/b.7z')),
        'PROXY proxy.example.test:8443',
      );
    });

    test('invalid override sets validationError and never falls back silently',
        () async {
      final resolver = WindowsProxyResolver(
        environment: <String, String>{
          'HTTPS_PROXY': 'http://127.0.0.1:8888',
        },
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: '127.0.0.1:9999',
        ),
      );

      for (final bad in <String>[
        'socks5://127.0.0.1:1080',
        '127.0.0.1:7890',
        'http://',
        'http://bad host:7890',
        'https://user:secret@proxy.example.test:8443',
        'ftp://proxy.test:21',
      ]) {
        final resolved = await resolver.resolve(proxyOverride: bad);
        expect(resolved.source, ProxyResolutionSource.override, reason: bad);
        expect(resolved.diagnosticMode, DiagnosticProxyMode.custom, reason: bad);
        expect(resolved.hasError, isTrue, reason: bad);
        expect(resolved.proxyUri, isNull, reason: bad);
      }
    });

    test('non-Windows environment HTTPS_PROXY > HTTP_PROXY > ALL_PROXY + NO_PROXY',
        () async {
      final resolver = WindowsProxyResolver(
        environment: <String, String>{
          'HTTPS_PROXY': 'http://127.0.0.1:7891',
          'HTTP_PROXY': 'http://127.0.0.1:7890',
          'ALL_PROXY': 'http://127.0.0.1:7892',
          'NO_PROXY': 'localhost, 127.*, *.internal.local',
        },
        isWindowsOverride: false,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: '127.0.0.1:9999',
        ),
      );

      final resolved = await resolver.resolve();
      expect(resolved.source, ProxyResolutionSource.environment);
      expect(resolved.diagnosticMode, DiagnosticProxyMode.system);
      expect(resolved.proxyUri?.port, 7891);
      expect(
        resolved.findProxyString(Uri.parse('https://github.com/file.7z')),
        'PROXY 127.0.0.1:7891',
      );
      expect(
        resolved.findProxyString(Uri.parse('http://localhost:9321/api')),
        'DIRECT',
      );
      expect(
        resolved.findProxyString(Uri.parse('https://nas.internal.local/a.7z')),
        'DIRECT',
      );
    });

    test('windows registry supports host:port and scheme=host:port forms',
        () async {
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: 'http=127.0.0.1:8080;https=127.0.0.1:8443',
          proxyOverride: '127.*;<local>',
        ),
      );

      final resolved = await resolver.resolve();
      expect(resolved.source, ProxyResolutionSource.windowsRegistry);
      expect(resolved.diagnosticMode, DiagnosticProxyMode.system);
      expect(resolved.proxyUri?.host, '127.0.0.1');
      expect(resolved.proxyUri?.port, 8443);
      expect(
        resolved.findProxyString(Uri.parse('http://intranet/pkg')),
        'DIRECT',
      );
      expect(
        resolved.findProxyString(Uri.parse('https://github.com/pkg')),
        'PROXY 127.0.0.1:8443',
      );
    });

    test('falls back to direct when registry disabled and no env set',
        () async {
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: false,
          proxyServer: '127.0.0.1:7890',
        ),
      );

      final resolved = await resolver.resolve();
      expect(resolved.source, ProxyResolutionSource.direct);
      expect(resolved.diagnosticMode, DiagnosticProxyMode.direct);
      expect(resolved.isDirect, isTrue);
    });

    test('parses real reg query stdout format cleanly', () {
      const regOutput = '''
HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings
    ProxyEnable    REG_DWORD    0x1
    ProxyServer    REG_SZ    127.0.0.1:7897
    ProxyOverride    REG_SZ    localhost;127.*;<local>
''';
      final parsed = WindowsProxyResolver.parseRegQueryOutput(regOutput);
      expect(parsed, isNotNull);
      expect(parsed!.proxyEnable, isTrue);
      expect(parsed.proxyServer, '127.0.0.1:7897');
      expect(parsed.proxyOverride, 'localhost;127.*;<local>');
    });

    test('coalesces concurrent in-flight registry queries and recovers after',
        () async {
      var calls = 0;
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: true,
        registryReader: () async {
          calls++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return const WindowsRegistryProxySettings(
            proxyEnable: true,
            proxyServer: '127.0.0.1:7897',
          );
        },
      );

      final results = await Future.wait<ResolvedProxy>(<Future<ResolvedProxy>>[
        resolver.resolve(),
        resolver.resolve(),
        resolver.resolve(),
      ]);
      expect(calls, 1);
      for (final resolved in results) {
        expect(resolved.source, ProxyResolutionSource.windowsRegistry);
        expect(resolved.proxyUri?.port, 7897);
      }

      final next = await resolver.resolve();
      expect(calls, 2);
      expect(next.proxyUri?.port, 7897);
    });

    test('falls back safely to direct when registry reader throws', () async {
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: true,
        registryReader: () async {
          throw StateError('simulated FFI failure');
        },
      );

      final resolved = await resolver.resolve();
      expect(resolved.source, ProxyResolutionSource.direct);
      expect(resolved.isDirect, isTrue);
    });

    test('live FFI registry reader executes without throwing on Windows',
        () async {
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{},
      );
      final resolved = await resolver.resolve();
      expect(resolved.hasError, isFalse);
      expect(
        resolved.source,
        anyOf(
          ProxyResolutionSource.windowsRegistry,
          ProxyResolutionSource.direct,
        ),
      );
    });

    test(
      'Windows system mode returns direct when ProxyEnable is 0 even if HTTP_PROXY env exists',
      () async {
        final resolver = WindowsProxyResolver(
          environment: const <String, String>{
            'HTTP_PROXY': 'http://127.0.0.1:7897',
            'HTTPS_PROXY': 'http://127.0.0.1:7897',
          },
          isWindowsOverride: true,
          registryReader: () async => const WindowsRegistryProxySettings(
            proxyEnable: false,
            proxyServer: '127.0.0.1:7897',
          ),
        );

        final resolved = await resolver.resolve(mode: VelaProxyMode.system);
        expect(resolved.source, ProxyResolutionSource.direct);
        expect(resolved.diagnosticMode, DiagnosticProxyMode.direct);
        expect(resolved.isDirect, isTrue);
        expect(resolved.proxyUri, isNull);
      },
    );

    test('direct mode ignores both Windows registry and environment variables',
        () async {
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{
          'HTTPS_PROXY': 'http://127.0.0.1:7897',
        },
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: '127.0.0.1:7897',
        ),
      );

      final resolved = await resolver.resolve(
        mode: VelaProxyMode.direct,
        proxyOverride: 'http://127.0.0.1:8888',
      );
      expect(resolved.source, ProxyResolutionSource.direct);
      expect(resolved.isDirect, isTrue);
    });

    test('custom mode parses only proxyOverride and reports validationError when invalid',
        () async {
      final resolver = WindowsProxyResolver(
        environment: const <String, String>{
          'HTTPS_PROXY': 'http://127.0.0.1:7897',
        },
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: '127.0.0.1:9999',
        ),
      );

      final valid = await resolver.resolve(
        mode: VelaProxyMode.custom,
        proxyOverride: 'http://127.0.0.1:7897',
      );
      expect(valid.source, ProxyResolutionSource.override);
      expect(valid.diagnosticMode, DiagnosticProxyMode.custom);
      expect(valid.hasError, isFalse);
      expect(valid.proxyUri?.port, 7897);

      final empty = await resolver.resolve(
        mode: VelaProxyMode.custom,
        proxyOverride: '',
      );
      expect(empty.hasError, isTrue);
      expect(empty.proxyUri, isNull);

      final invalid = await resolver.resolve(
        mode: VelaProxyMode.custom,
        proxyOverride: 'socks5://127.0.0.1:1080',
      );
      expect(invalid.hasError, isTrue);
      expect(invalid.proxyUri, isNull);
    });
  });

  group('StartupDiagnosticsSummary proxy mode redaction', () {
    test('records only proxy mode and never custom host, port, or password',
        () async {
      const snapshot = StartupEnvironmentSnapshot(status: StartupStatus.ready);
      final text = StartupDiagnosticsSummary.redact(
        StartupDiagnosticsSummary.compose(
          snapshot: snapshot,
          enhancementProxyMode: DiagnosticProxyMode.custom,
          managedRuntimeDisplay:
              r'%LOCALAPPDATA%\Vela\enhancement_runtime · installedBaseOnly (3.12.5)',
          generatedAt: DateTime.utc(2026, 12, 1),
        ),
      );

      expect(text, contains('下载代理模式: custom'));
      expect(text, contains('托管增强运行时: %LOCALAPPDATA%\\Vela\\enhancement_runtime'));
      expect(text, isNot(contains('7890')));
      expect(text, isNot(contains('8443')));
      expect(text, isNot(contains('secret')));
    });
  });
}
