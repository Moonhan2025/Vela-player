import 'package:flutter_test/flutter_test.dart';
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
        proxyOverride: 'https://user:secret@proxy.example.test:8443',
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
        'ftp://proxy.test:21',
      ]) {
        final resolved = await resolver.resolve(proxyOverride: bad);
        expect(resolved.source, ProxyResolutionSource.override, reason: bad);
        expect(resolved.diagnosticMode, DiagnosticProxyMode.custom, reason: bad);
        expect(resolved.hasError, isTrue, reason: bad);
        expect(resolved.proxyUri, isNull, reason: bad);
      }
    });

    test('environment HTTPS_PROXY > HTTP_PROXY > ALL_PROXY + NO_PROXY',
        () async {
      final resolver = WindowsProxyResolver(
        environment: <String, String>{
          'HTTPS_PROXY': 'http://127.0.0.1:7891',
          'HTTP_PROXY': 'http://127.0.0.1:7890',
          'ALL_PROXY': 'http://127.0.0.1:7892',
          'NO_PROXY': 'localhost, 127.*, *.internal.local',
        },
        isWindowsOverride: true,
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
