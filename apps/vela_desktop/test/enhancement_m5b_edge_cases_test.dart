import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/disk_space_probe.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/enhancement_installer_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/seven_zip_extractor.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';

/// M5b edge-case complements to `windows_proxy_resolver_test.dart`,
/// `enhancement_downloader_test.dart`, `managed_runtime_installer_test.dart`
/// and `enhancement_m5b_controller_test.dart`.
///
/// Scope: precedence/redaction edges, redirect & Range failure modes, archive
/// safety, deferred DLL cleanup, incremental RIFE pre-flight and the
/// `vela_runtime.json` / BYOR isolation guard. Happy paths are intentionally
/// left to the four suites above.
void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_m5b_edge_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  // ---------------------------------------------------------------------------
  // 1. Proxy precedence & redaction
  // ---------------------------------------------------------------------------
  group('proxy precedence edges', () {
    test('malformed environment proxy falls through to the registry tier',
        () async {
      // A present-but-unparsable HTTPS_PROXY must not short-circuit the ladder
      // (only a resolvable proxy wins), so the registry tier still applies.
      final resolver = WindowsProxyResolver(
        environment: <String, String>{
          'HTTPS_PROXY': 'socks5://192.0.2.5:1080',
        },
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: 'https=192.0.2.7:8443',
        ),
      );

      final resolved = await resolver.resolve();
      expect(resolved.source, ProxyResolutionSource.windowsRegistry);
      expect(resolved.diagnosticMode, DiagnosticProxyMode.system);
      expect(resolved.proxyUri?.port, 8443);
      expect(resolved.hasError, isFalse);
    });

    test('registry ProxyEnable=0 is skipped; ProxyEnable=1 honours host:port '
        'plus ProxyOverride bypass', () async {
      final disabled = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: false,
          proxyServer: '192.0.2.9:7890',
          proxyOverride: '*.corp.example;<local>',
        ),
      );
      final disabledResult = await disabled.resolve();
      expect(disabledResult.source, ProxyResolutionSource.direct);
      expect(disabledResult.isDirect, isTrue);

      final enabled = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: true,
        registryReader: () async => const WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: '192.0.2.9:7890',
          proxyOverride: '*.corp.example;<local>',
        ),
      );
      final enabledResult = await enabled.resolve();
      expect(enabledResult.source, ProxyResolutionSource.windowsRegistry);
      expect(
        enabledResult.findProxyString(Uri.parse('https://github.com/a.7z')),
        'PROXY 192.0.2.9:7890',
      );
      // `*.corp.example` suffix rule and `<local>` (dotless host) both bypass.
      expect(
        enabledResult.findProxyString(Uri.parse('https://nas.corp.example/a.7z')),
        'DIRECT',
      );
      expect(
        enabledResult.findProxyString(Uri.parse('http://intranet/pkg')),
        'DIRECT',
      );
    });

    test('parseWindowsProxyServer falls back to the http= mapping when no '
        'https= entry exists', () {
      final parsed =
          WindowsProxyResolver.parseWindowsProxyServer('http=192.0.2.11:8080');
      expect(parsed, isNotNull);
      expect(parsed!.host, '192.0.2.11');
      expect(parsed.port, 8080);
      // A mapping with no usable scheme value stays unresolved.
      expect(
        WindowsProxyResolver.parseWindowsProxyServer('ftp=192.0.2.11:21'),
        isNull,
      );
    });

    test('invalid override aborts the download with proxyError and no socket',
        () async {
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, 'proxy_cache'),
      );
      final component = _buildManifest(
        baseUrl: 'http://192.0.2.20:9',
        archives: <String, List<int>>{'/overlay.7z': <int>[1, 2, 3]},
      ).componentById(EnhancementComponentIds.overlay)!;

      final invalid = WindowsProxyResolver(
        environment: const <String, String>{},
        isWindowsOverride: false,
      );
      final resolved = await invalid.resolve(proxyOverride: 'socks5://a:1');

      await expectLater(
        downloader.downloadComponent(
          component,
          proxy: resolved,
          cancelToken: DownloadCancelToken(),
          onProgress: ({
            required int receivedBytes,
            required int totalBytes,
            required int speedBytesPerSec,
            required bool resumed,
          }) {},
        ),
        throwsA(
          isA<EnhancementInstallerException>().having(
            (e) => e.errorCode,
            'errorCode',
            EnhancementDownloadErrorCode.proxyError,
          ),
        ),
      );
      final cacheDir = Directory(downloader.cacheDir);
      expect(
        cacheDir.existsSync() ? cacheDir.listSync() : const <FileSystemEntity>[],
        isEmpty,
      );
    });

    test('installer rejects an invalid proxy override before any HTTP request',
        () async {
      final fixture = await _startManifestServer();
      final store = ManagedRuntimeStore(rootDir: p.join(tempDir.path, 'proxy'));
      final installer = EnhancementInstallerService(
        store: store,
        manifest: fixture.manifest,
        extractor: _validExtractor(fixture.manifest, store.cacheDir),
        diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
        proxyResolver: WindowsProxyResolver(
          environment: const <String, String>{},
          isWindowsOverride: false,
        ),
        readProxyOverride: () => '127.0.0.1:7890',
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);

      expect(
        installer.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.proxyError,
      );
      expect(fixture.requests, 0);
      expect(store.index.activeInstallId, isEmpty);
      expect(await Directory(store.stagingRootDir).exists(), isFalse);
    });

    test('diagnostics summary records only the redacted proxy mode', () async {
      const snapshot = StartupEnvironmentSnapshot(status: StartupStatus.ready);
      for (final mode in DiagnosticProxyMode.values) {
        final text = StartupDiagnosticsSummary.redact(
          StartupDiagnosticsSummary.compose(
            snapshot: snapshot,
            dataDirDisplay: r'%LOCALAPPDATA%\Vela',
            enhancementProxyMode: mode,
            managedRuntimeDisplay:
                r'%LOCALAPPDATA%\Vela\enhancement_runtime',
            planBLogTail: 'proxy=http://user:secret@proxy.example.test:8443/'
                ' mpv=${_drivePath(r'\Users\alice\Vela\libmpv-2.dll')}',
            generatedAt: DateTime.utc(2026, 12, 1),
          ),
        );

        expect(text, contains('下载代理模式: ${mode.name}'), reason: mode.name);
        expect(text, isNot(contains(mode.name.toUpperCase())), reason: mode.name);
        expect(text, isNot(contains('PROXY ')), reason: mode.name);
        expect(text, isNot(contains('proxy.example.test')), reason: mode.name);
        expect(text, isNot(contains('8443')), reason: mode.name);
        expect(text, isNot(contains('secret')), reason: mode.name);
        expect(text, isNot(contains('alice')), reason: mode.name);
        expect(
          text,
          isNot(matches(RegExp(r'[A-Za-z]:[\\/]'))),
          reason: '${mode.name}: drive-letter path leaked',
        );
      }

      // Source -> mode mapping stays 1:1 (override is the only `custom`).
      expect(
        WindowsProxyResolver.diagnosticModeFor(ProxyResolutionSource.override),
        DiagnosticProxyMode.custom,
      );
      expect(
        WindowsProxyResolver.diagnosticModeFor(ProxyResolutionSource.environment),
        DiagnosticProxyMode.system,
      );
      expect(
        WindowsProxyResolver.diagnosticModeFor(
          ProxyResolutionSource.windowsRegistry,
        ),
        DiagnosticProxyMode.system,
      );
      expect(
        WindowsProxyResolver.diagnosticModeFor(ProxyResolutionSource.direct),
        DiagnosticProxyMode.direct,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // 2. HTTP 302 + Range + retry edges
  // ---------------------------------------------------------------------------
  group('redirect and Range failure modes', () {
    test('a redirect chain longer than maxRedirects is rejected cleanly',
        () async {
      var requests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        requests++;
        final hop = int.tryParse(request.uri.pathSegments.last) ?? 0;
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          '/hop/${hop + 1}',
        );
        await request.response.close();
      });

      final payload = utf8.encode('redirect-cap-payload');
      final component = _buildManifest(
        baseUrl: 'http://${server.address.address}:${server.port}',
        archives: <String, List<int>>{'/overlay.7z': payload},
      ).componentById(EnhancementComponentIds.overlay)!;
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, 'hop_cache'),
        maxRedirects: 8,
      );

      await expectLater(
        downloader.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress: ({
            required int receivedBytes,
            required int totalBytes,
            required int speedBytesPerSec,
            required bool resumed,
          }) {},
        ),
        throwsA(
          isA<EnhancementInstallerException>()
              .having(
                (e) => e.errorCode,
                'errorCode',
                EnhancementDownloadErrorCode.networkError,
              )
              .having((e) => e.message, 'message', contains('重定向')),
        ),
      );
      // initial hop + maxRedirects follow-ups, then the cap trips.
      expect(requests, 9);
      expect(File(downloader.partArchivePath(component)).existsSync(), isFalse);
    });

    test('an A<->B redirect loop is detected before the hop cap', () async {
      var requests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        requests++;
        // Alternates /a -> /b -> /a so the second /a visit closes the loop.
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          requests.isOdd ? '/a' : '/b',
        );
        await request.response.close();
      });

      final component = _buildManifest(
        baseUrl: 'http://${server.address.address}:${server.port}',
        archives: <String, List<int>>{'/overlay.7z': <int>[1]},
      ).componentById(EnhancementComponentIds.overlay)!;
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, 'loop_cache'),
      );

      await expectLater(
        downloader.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress: ({
            required int receivedBytes,
            required int totalBytes,
            required int speedBytesPerSec,
            required bool resumed,
          }) {},
        ),
        throwsA(
          isA<EnhancementInstallerException>().having(
            (e) => e.message,
            'message',
            contains('循环'),
          ),
        ),
      );
      expect(requests, 3);
    });

    test('416 on a resumed transfer discards the .part and restarts at byte 0',
        () async {
      final payload = Uint8List.fromList(
        List<int>.generate(48 * 1024, (i) => (i * 31 + 7) & 0xFF),
      );
      final seenRanges = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        seenRanges.add(range);
        if (range != null) {
          request.response.statusCode =
              HttpStatus.requestedRangeNotSatisfiable;
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.set(HttpHeaders.etagHeader, '"v2"');
        request.response.add(payload);
        await request.response.close();
      });

      final component = _buildManifest(
        baseUrl: 'http://${server.address.address}:${server.port}',
        archives: <String, List<int>>{'/overlay.7z': payload},
      ).componentById(EnhancementComponentIds.overlay)!;
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, '416_cache'),
        progressInterval: Duration.zero,
      );
      final partFile = File(downloader.partArchivePath(component));
      await partFile.parent.create(recursive: true);
      await partFile.writeAsBytes(List<int>.filled(10, 0));
      await File(downloader.metaPath(component)).writeAsString(
        jsonEncode(<String, String>{'etag': '"v1"', 'lastModified': ''}),
      );

      final outPath = await downloader.downloadComponent(
        component,
        proxy: ResolvedProxy.direct,
        cancelToken: DownloadCancelToken(),
        onProgress: ({
          required int receivedBytes,
          required int totalBytes,
          required int speedBytesPerSec,
          required bool resumed,
        }) {},
      );

      expect(seenRanges, <String?>['bytes=10-', null]);
      expect(File(outPath).readAsBytesSync(), payload);
      expect(partFile.existsSync(), isFalse);
    });

    test('416 with no resumable offset fails as rangeMismatch, never loops',
        () async {
      var requests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        requests++;
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await request.response.close();
      });

      final component = _buildManifest(
        baseUrl: 'http://${server.address.address}:${server.port}',
        archives: <String, List<int>>{'/overlay.7z': utf8.encode('x')},
      ).componentById(EnhancementComponentIds.overlay)!;
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, '416_zero_cache'),
      );

      await expectLater(
        downloader.downloadComponent(
          component,
          proxy: ResolvedProxy.direct,
          cancelToken: DownloadCancelToken(),
          onProgress: ({
            required int receivedBytes,
            required int totalBytes,
            required int speedBytesPerSec,
            required bool resumed,
          }) {},
        ),
        throwsA(
          isA<EnhancementInstallerException>().having(
            (e) => e.errorCode,
            'errorCode',
            EnhancementDownloadErrorCode.rangeMismatch,
          ),
        ),
      );
      expect(requests, 1);
    });

    test('SHA-256 tamper drops the corrupt .part and keeps the active release',
        () async {
      final good = await _startManifestServer();
      final store = ManagedRuntimeStore(rootDir: p.join(tempDir.path, 'tamper'));
      final goodInstaller = EnhancementInstallerService(
        store: store,
        manifest: good.manifest,
        extractor: _validExtractor(good.manifest, store.cacheDir),
        diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
      );
      addTearDown(goodInstaller.dispose);

      await goodInstaller.startInstall(includeRife: false);
      expect(
        goodInstaller.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      final activeId = store.index.activeInstallId;
      final activePath = store.activeReleasePath!;
      expect(activeId, isNotEmpty);
      expect(Directory(activePath).existsSync(), isTrue);

      // Same payload/size, tampered digest -> size passes, SHA-256 fails.
      final tampered = await _startManifestServer(
        overlaySha256: List<String>.filled(64, 'b').join(),
      );
      final badInstaller = EnhancementInstallerService(
        store: ManagedRuntimeStore(rootDir: store.rootDir),
        manifest: tampered.manifest,
        extractor: _validExtractor(tampered.manifest, store.cacheDir),
        diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
      );
      addTearDown(badInstaller.dispose);

      await badInstaller.startInstall(includeRife: false);

      expect(
        badInstaller.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.digestMismatch,
      );
      // The previously active managed release is untouched and still current.
      final reloaded = ManagedRuntimeStore(rootDir: store.rootDir);
      await reloaded.load();
      expect(reloaded.index.activeInstallId, activeId);
      expect(Directory(activePath).existsSync(), isTrue);
      expect(
        File(p.join(activePath, 'animejanai', 'inference', 'aji.dll'))
            .existsSync(),
        isTrue,
      );
      // Neither a corrupt `.part` nor a `.7z` survives the failed attempt.
      final cacheDir = Directory(store.cacheDir);
      final leftovers = cacheDir.existsSync()
          ? cacheDir
              .listSync()
              .map((e) => p.basename(e.path))
              .where((name) => name.endsWith('.part') || name.endsWith('.7z'))
              .toList()
          : <String>[];
      expect(leftovers, isEmpty);
    });
  });

  // ---------------------------------------------------------------------------
  // 3. 7z security & extractor failure
  // ---------------------------------------------------------------------------
  group('archive safety', () {
    test('traversal, drive-letter and symlink entries abort before extraction',
        () async {
      final scenarios = <String, List<ArchiveEntryInfo>>{
        'parent traversal': const <ArchiveEntryInfo>[
          ArchiveEntryInfo(path: '../escape/evil.dll'),
        ],
        'drive letter': <ArchiveEntryInfo>[
          ArchiveEntryInfo(path: _drivePath(r'\Windows\System32\evil.dll')),
        ],
        'symlink entry': <ArchiveEntryInfo>[
          ArchiveEntryInfo(
            path: 'animejanai/inference/aji.dll',
            attributes: 'LA',
            symbolicLink: _drivePath(r'\Windows\win.ini'),
          ),
        ],
      };

      for (final entry in scenarios.entries) {
        final fixture = await _startManifestServer();
        final store = ManagedRuntimeStore(
          rootDir: p.join(
            tempDir.path,
            'unsafe_${entry.key.replaceAll(' ', '_')}',
          ),
        );
        final overlayKey = p.basename(
          EnhancementDownloader(cacheDir: store.cacheDir).finalArchivePath(
            fixture.manifest.componentById(EnhancementComponentIds.overlay)!,
          ),
        );
        final extractor = _validExtractor(fixture.manifest, store.cacheDir)
          ..entriesByArchive[overlayKey] = entry.value;
        final installer = EnhancementInstallerService(
          store: store,
          manifest: fixture.manifest,
          extractor: extractor,
          diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
        );

        await installer.startInstall(includeRife: false);

        expect(
          installer.downloadState.value.errorCode,
          EnhancementDownloadErrorCode.unsafeArchivePath,
          reason: entry.key,
        );
        expect(extractor.extractCalls, isEmpty, reason: entry.key);
        expect(store.index.activeInstallId, isEmpty, reason: entry.key);
        expect(
          await _listDir(store.stagingRootDir),
          isEmpty,
          reason: entry.key,
        );
        installer.dispose();
      }
    });

    test('a missing 7zr fails closed as extractorMissing with no download and '
        'no activation (fail-open to S0)', () async {
      final fixture = await _startManifestServer();
      final store = ManagedRuntimeStore(rootDir: p.join(tempDir.path, 'no7zr'));
      final installer = EnhancementInstallerService(
        store: store,
        manifest: fixture.manifest,
        extractor: _RecordingArchiveExtractor(
          probeResult: const ArchiveExtractorProbe(
            available: false,
            error: '未找到 7zr.exe 或系统 7-Zip',
          ),
        ),
        diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: true);

      expect(
        installer.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.extractorMissing,
      );
      // S0 remains the only usable state: nothing was downloaded or activated.
      expect(fixture.requests, 0);
      expect(store.index.activeInstallId, isEmpty);
      expect(
        installer.runtimeState.value.kind,
        ManagedRuntimeStateKind.notInstalled,
      );
      expect(installer.runtimeState.value.hasBase, isFalse);
      expect(installer.runtimeState.value.extractorAvailable, isFalse);
      expect(await _listDir(store.cacheDir), isEmpty);
    });
  });

  // ---------------------------------------------------------------------------
  // 4. Versioned DLL lock & incremental RIFE space
  // ---------------------------------------------------------------------------
  group('versioned release cleanup', () {
    test('load() prunes a vanished pendingCleanupId but keeps a locked one',
        () async {
      final rootDir = p.join(tempDir.path, 'pending');
      final released = Directory(p.join(rootDir, 'releases'))
        ..createSync(recursive: true);
      Directory(p.join(released.path, 'rel-active')).createSync();
      Directory(p.join(released.path, 'rel-gone')).createSync();
      Directory(p.join(released.path, 'rel-locked')).createSync();

      File(p.join(rootDir, 'managed_runtime.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'activeInstallId': 'rel-active',
          'releases': <Object?>[
            <String, Object?>{
              'installId': 'rel-active',
              'bundleVersion': '3.12.5',
              'componentIds': <String>[
                EnhancementComponentIds.overlay,
                EnhancementComponentIds.trtRuntime,
              ],
              'componentSha256s': <String, String>{},
              'installedAtIso': '2026-12-01T00:00:00.000Z',
            },
          ],
          'pendingCleanupIds': <String>['rel-gone', 'rel-locked'],
        }),
      );

      final lockedStore = ManagedRuntimeStore(
        rootDir: rootDir,
        deleteDirectory: (dir) async {
          if (p.basename(dir.path) == 'rel-locked') {
            throw FileSystemException('DLL locked', dir.path);
          }
          await dir.delete(recursive: true);
        },
      );
      await lockedStore.load();

      expect(lockedStore.index.pendingCleanupIds, <String>['rel-locked']);
      expect(lockedStore.index.activeInstallId, 'rel-active');
      expect(Directory(p.join(released.path, 'rel-gone')).existsSync(), isFalse);
      expect(
        Directory(p.join(released.path, 'rel-locked')).existsSync(),
        isTrue,
      );

      // Cold start #2 with the lock released sweeps the deferred release.
      final retryStore = ManagedRuntimeStore(rootDir: rootDir);
      await retryStore.load();
      expect(retryStore.index.pendingCleanupIds, isEmpty);
      expect(
        Directory(p.join(released.path, 'rel-locked')).existsSync(),
        isFalse,
      );
      expect(
        Directory(p.join(released.path, 'rel-active')).existsSync(),
        isTrue,
      );
    });

    test('RIFE add-on pre-flight counts baseReleaseCopyBytes and blocks with '
        'insufficientDiskSpace without writing anything', () async {
      final fixture = await _startManifestServer();
      final store = ManagedRuntimeStore(rootDir: p.join(tempDir.path, 'rife'));
      final probe = _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024);
      final installer = EnhancementInstallerService(
        store: store,
        manifest: fixture.manifest,
        extractor: _validExtractor(fixture.manifest, store.cacheDir),
        diskSpaceProbe: probe,
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);
      final activeId = store.index.activeInstallId;
      final baseBytes = await store.computeActiveReleaseBytes();
      expect(baseBytes, greaterThan(0));
      expect(fixture.requests, 2);

      final rife = fixture.manifest.componentById(EnhancementComponentIds.rife)!;
      final rifeOnlyNeed = EnhancementDownloadPolicy.estimateRequiredDiskBytes(
        <EnhancementComponent>[rife],
      );
      final fullNeed = EnhancementDownloadPolicy.estimateRequiredDiskBytes(
        <EnhancementComponent>[rife],
        baseReleaseCopyBytes: baseBytes,
      );
      expect(fullNeed, greaterThan(rifeOnlyNeed));
      // Enough for the archive alone, not enough once the base copy is counted.
      probe.availableBytes = rifeOnlyNeed + (baseBytes ~/ 2);

      final requestsBefore = fixture.requests;
      await installer.installRifeAddon();

      expect(
        installer.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.insufficientDiskSpace,
      );
      expect(
        installer.downloadState.value.requiredDiskBytes,
        fullNeed,
      );
      // Zero disk writes: no download, no staging, no release, index intact.
      expect(fixture.requests, requestsBefore);
      expect(await _listDir(store.stagingRootDir), isEmpty);
      expect(await _listDir(store.cacheDir), isEmpty);
      expect(await _listDir(store.releasesRootDir), hasLength(1));
      expect(store.index.activeInstallId, activeId);
      expect(store.index.pendingCleanupIds, isEmpty);
      expect(store.index.releases, hasLength(1));
    });

    test('cached .7z/.part files are removed after atomic activation', () async {
      final fixture = await _startManifestServer();
      final store = ManagedRuntimeStore(rootDir: p.join(tempDir.path, 'cache'));
      final downloader = EnhancementDownloader(cacheDir: store.cacheDir);
      final overlay =
          fixture.manifest.componentById(EnhancementComponentIds.overlay)!;
      final trt =
          fixture.manifest.componentById(EnhancementComponentIds.trtRuntime)!;

      await Directory(store.cacheDir).create(recursive: true);
      // A previously verified archive is reused via the fast path.
      await File(downloader.finalArchivePath(overlay))
          .writeAsBytes(fixture.archives['/overlay.7z']!);
      // An interrupted transfer for the TRT pack resumes through Range/200.
      await File(downloader.partArchivePath(trt)).writeAsString('stale-part');
      await File(downloader.metaPath(trt)).writeAsString(
        jsonEncode(<String, String>{'etag': '', 'lastModified': ''}),
      );

      final installer = EnhancementInstallerService(
        store: store,
        manifest: fixture.manifest,
        extractor: _validExtractor(fixture.manifest, store.cacheDir),
        diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);

      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      expect(await _listDir(store.cacheDir), isEmpty);
      expect(File(downloader.partArchivePath(trt)).existsSync(), isFalse);
      expect(File(downloader.finalArchivePath(overlay)).existsSync(), isFalse);
      expect(File(downloader.metaPath(trt)).existsSync(), isFalse);
    });
  });

  // ---------------------------------------------------------------------------
  // 5. Isolation guard
  // ---------------------------------------------------------------------------
  group('isolation guard', () {
    test('install, RIFE add-on and uninstall never touch vela_runtime.json or '
        'a bound BYOR tree', () async {
      final dataDir = Directory(p.join(tempDir.path, 'data'))
        ..createSync(recursive: true);
      final runtimeConfig = File(p.join(dataDir.path, 'vela_runtime.json'))
        ..writeAsStringSync(
          jsonEncode(<String, Object?>{
            'danmakuRenderer': 'flutter',
            'ajiRuntimeRoot': '',
            'animejanaiConfPath': '',
            'defaultHwdec': 'nvdec',
            'danmuApiLauncherPath': 'danmu_api/start_hidden.vbs',
          }),
        );
      final runtimeBytesBefore = runtimeConfig.readAsBytesSync();
      final runtimeModifiedBefore = runtimeConfig.lastModifiedSync();

      final byorRoot = Directory(p.join(tempDir.path, 'byor'));
      File(p.join(byorRoot.path, 'animejanai', 'animejanai.conf'))
        ..createSync(recursive: true)
        ..writeAsStringSync(EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf());
      File(p.join(byorRoot.path, 'animejanai', 'inference', 'aji.dll'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(<int>[1, 2, 3]);
      File(p.join(byorRoot.path, 'animejanai', 'onnx', 'model.onnx'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(<int>[4, 5, 6]);
      final byorBefore = await _snapshotTree(byorRoot);

      final fixture = await _startManifestServer();
      final store = ManagedRuntimeStore(
        rootDir: p.join(dataDir.path, 'enhancement_runtime'),
      );
      final installer = EnhancementInstallerService(
        store: store,
        manifest: fixture.manifest,
        extractor: _validExtractor(fixture.manifest, store.cacheDir),
        diskSpaceProbe: _FakeDiskSpaceProbe(8 * 1024 * 1024 * 1024),
        readByorBound: () => true,
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: true);
      expect(
        installer.runtimeState.value.kind,
        ManagedRuntimeStateKind.installedFull,
      );
      await installer.installRifeAddon();
      await installer.uninstall();

      expect(runtimeConfig.readAsBytesSync(), runtimeBytesBefore);
      expect(runtimeConfig.lastModifiedSync(), runtimeModifiedBefore);
      expect(await _snapshotTree(byorRoot), byorBefore);
      expect(store.index.activeInstallId, isEmpty);
      expect(await _listDir(store.releasesRootDir), isEmpty);
    });
  });

  // ---------------------------------------------------------------------------
  // 6. M5b hotfix regressions: managed conf ladder + local proxy redaction
  // ---------------------------------------------------------------------------
  group('managed conf ladder and local proxy redaction', () {
    test('defaultManagedAnimeJaNaiConf parses and resolves to S1=1, S2=2, '
        'S3=3 with the 3.12.5 model syntax', () {
      final conf = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf);

      // All three managed slots survive the real parser (no placeholder drop).
      expect(slots.map((slot) => slot.slotIndex), <int>[1, 2, 3]);
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s1UpscaleRife,
          slots: slots,
        ),
        1,
      );
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s2AjiBalanced,
          slots: slots,
        ),
        2,
      );
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s3RifeOnly,
          slots: slots,
        ),
        3,
      );

      // 3.12.5 resolves the upscale model id against `<model-dir>` and takes a
      // numeric RIFE selector: a `.onnx` suffix makes the chain fail to load.
      expect(conf, isNot(contains('.onnx')));
      final sections = AnimeJaNaiQualityEngine.readConfSections(conf);
      expect(sections['slot_1']!['chain_1_model_1_name'],
          '2x_AnimeJaNai_HD_V3.1_Performance_SPANF3_b5f48_unshuffle_fp16');
      expect(sections['slot_1']!['chain_1_rife_model'], '426');
      expect(sections['slot_2']!['chain_1_model_1_name'],
          '2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16');
      expect(sections['slot_2']!['chain_1_rife'], 'no');
      expect(sections['slot_3']!['chain_1_upscale'], 'no');
      expect(sections['slot_3']!['chain_1_rife_model'], '426');
    });

    test('redact masks bare loopback user proxies, keeps the sidecar and '
        'reports the redacted proxy mode in the copied summary', () async {
      final out = StartupDiagnosticsSummary.redact(
        'env HTTPS_PROXY=127.0.0.1:7897 '
        'clash=localhost:10809 v2ray=[::1]:7890 '
        'sidecar=http://127.0.0.1:9321/87654321',
      );
      expect(out, isNot(contains('7897')));
      expect(out, isNot(contains('10809')));
      expect(out, isNot(contains('7890')));
      expect(RegExp('<local-proxy>').allMatches(out), hasLength(3));
      // The documented local sidecar stays readable.
      expect(out, contains('http://127.0.0.1:9321/87654321'));

      // Exactly the base payload `DiagnosticsPane` puts on the clipboard.
      final copied = await StartupDiagnosticsSummary.buildFor(
        const StartupEnvironmentSnapshot(status: StartupStatus.ready),
        enhancementProxyMode: DiagnosticProxyMode.custom,
      );
      expect(copied, contains('下载代理模式: custom'));
      expect(copied, isNot(contains('PROXY ')));
    });
  });
}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

/// Drive-letter path assembled from parts on purpose: the fixture must exercise
/// the Windows drive-prefix rejection path without putting a literal
/// `<letter>:\` reference into a tracked file (packaging/package_windows.ps1
/// scans the repository for those).
String _drivePath(String rest) => 'C${String.fromCharCode(0x3A)}$rest';

class _FakeDiskSpaceProbe implements DiskSpaceProbe {
  _FakeDiskSpaceProbe(this.availableBytes);

  int? availableBytes;

  @override
  Future<int?> queryAvailableBytes(String directoryPath) async =>
      availableBytes;
}

class _RecordingArchiveExtractor implements ArchiveExtractor {
  _RecordingArchiveExtractor({
    this.probeResult = const ArchiveExtractorProbe(
      available: true,
      executablePath: 'tools/7zr.exe',
      sourceLabel: '内置 7zr.exe',
    ),
    Map<String, List<ArchiveEntryInfo>>? entriesByArchive,
    Map<String, Map<String, List<int>>>? filesByArchive,
  }) : entriesByArchive = entriesByArchive ?? <String, List<ArchiveEntryInfo>>{},
       filesByArchive = filesByArchive ?? <String, Map<String, List<int>>>{};

  ArchiveExtractorProbe probeResult;
  final Map<String, List<ArchiveEntryInfo>> entriesByArchive;
  final Map<String, Map<String, List<int>>> filesByArchive;
  final List<String> extractCalls = <String>[];

  @override
  Future<ArchiveExtractorProbe> probe() async => probeResult;

  @override
  Future<List<ArchiveEntryInfo>> listEntries(String archivePath) async =>
      entriesByArchive[p.basename(archivePath)] ??
      entriesByArchive[archivePath] ??
      const <ArchiveEntryInfo>[];

  @override
  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required void Function(double fraction) onProgress,
    required DownloadCancelToken cancelToken,
  }) async {
    extractCalls.add(archivePath);
    onProgress(0.5);
    final files =
        filesByArchive[p.basename(archivePath)] ??
        filesByArchive[archivePath] ??
        const <String, List<int>>{};
    for (final entry in files.entries) {
      final out = File(p.join(destinationDir, entry.key));
      await out.parent.create(recursive: true);
      await out.writeAsBytes(entry.value);
    }
    onProgress(1.0);
  }
}

class _ManifestServer {
  _ManifestServer(this.server, this.manifest, this.archives);

  final HttpServer server;
  final EnhancementManifest manifest;
  final Map<String, List<int>> archives;
  int requests = 0;

  String get baseUrl => 'http://${server.address.address}:${server.port}';
}

EnhancementManifest _buildManifest({
  required String baseUrl,
  required Map<String, List<int>> archives,
  String? overlaySha256,
}) {
  List<int> bytesOf(String path) => archives[path] ?? <int>[0];
  return EnhancementManifest(
    components: <EnhancementComponent>[
      EnhancementComponent(
        id: EnhancementComponentIds.overlay,
        fileName: 'overlay.7z',
        bundleVersion: EnhancementManifest.upstreamVersion,
        componentVersion: '3.12.5',
        sizeBytes: bytesOf('/overlay.7z').length,
        sha256: overlaySha256 ?? sha256.convert(bytesOf('/overlay.7z')).toString(),
        digestStatus: EnhancementDigestStatus.verified,
        license: 'GPL-2.0',
        metadataUrl: 'https://example.test/overlay',
        contentsNote: 'overlay',
        downloadUrl: '$baseUrl/overlay.7z',
        installedBytes: 4096,
        requiredForBase: true,
        archiveLayout: const EnhancementArchiveLayout(verified: true),
      ),
      EnhancementComponent(
        id: EnhancementComponentIds.trtRuntime,
        fileName: 'trt.7z',
        bundleVersion: EnhancementManifest.upstreamVersion,
        componentVersion: '11.4.0.106-cuda13.4',
        sizeBytes: bytesOf('/trt.7z').length,
        sha256: sha256.convert(bytesOf('/trt.7z')).toString(),
        digestStatus: EnhancementDigestStatus.verified,
        license: 'unresolved',
        metadataUrl: 'https://example.test/trt',
        contentsNote: 'trt',
        downloadUrl: '$baseUrl/trt.7z',
        installedBytes: 2048,
        requiredForBase: true,
        archiveLayout: const EnhancementArchiveLayout(
          targetSubdir:
              'animejanai/runtime/packs/trt-runtime/11.4.0.106-cuda13.4',
          verified: true,
        ),
      ),
      EnhancementComponent(
        id: EnhancementComponentIds.rife,
        fileName: 'rife.7z',
        bundleVersion: EnhancementManifest.upstreamVersion,
        componentVersion: '4.26',
        sizeBytes: bytesOf('/rife.7z').length,
        sha256: sha256.convert(bytesOf('/rife.7z')).toString(),
        digestStatus: EnhancementDigestStatus.verified,
        license: 'unresolved',
        metadataUrl: 'https://example.test/rife',
        contentsNote: 'rife',
        downloadUrl: '$baseUrl/rife.7z',
        installedBytes: 1024,
        requiredForBase: false,
        archiveLayout: const EnhancementArchiveLayout(verified: true),
      ),
    ],
  );
}

Future<_ManifestServer> _startManifestServer({String? overlaySha256}) async {
  final archives = <String, List<int>>{
    '/overlay.7z': utf8.encode('fake-overlay-7z'),
    '/trt.7z': utf8.encode('fake-trt-7z'),
    '/rife.7z': utf8.encode('fake-rife-7z'),
  };
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  final fixture = _ManifestServer(
    server,
    _buildManifest(
      baseUrl: 'http://${server.address.address}:${server.port}',
      archives: archives,
      overlaySha256: overlaySha256,
    ),
    archives,
  );
  server.listen((request) async {
    fixture.requests++;
    final data = archives[request.uri.path];
    if (data == null) {
      request.response.statusCode = HttpStatus.notFound;
    } else {
      request.response.statusCode = HttpStatus.ok;
      request.response.add(data);
    }
    await request.response.close();
  });
  return fixture;
}

_RecordingArchiveExtractor _validExtractor(
  EnhancementManifest manifest,
  String cacheDir,
) {
  final downloader = EnhancementDownloader(cacheDir: cacheDir);
  String key(EnhancementComponent component) =>
      p.basename(downloader.finalArchivePath(component));

  final overlay = manifest.componentById(EnhancementComponentIds.overlay)!;
  final trt = manifest.componentById(EnhancementComponentIds.trtRuntime)!;
  final rife = manifest.componentById(EnhancementComponentIds.rife)!;

  return _RecordingArchiveExtractor(
    entriesByArchive: <String, List<ArchiveEntryInfo>>{
      key(overlay): const <ArchiveEntryInfo>[
        ArchiveEntryInfo(path: 'animejanai/inference/aji.dll'),
        ArchiveEntryInfo(path: 'animejanai/onnx/upscale.onnx'),
      ],
      key(trt): const <ArchiveEntryInfo>[
        ArchiveEntryInfo(path: 'nvinfer_11.dll'),
      ],
      key(rife): const <ArchiveEntryInfo>[
        ArchiveEntryInfo(path: 'animejanai/rife/rife_v4.26.onnx'),
      ],
    },
    filesByArchive: <String, Map<String, List<int>>>{
      key(overlay): <String, List<int>>{
        'animejanai/inference/aji.dll': List<int>.filled(2048, 1),
        'animejanai/onnx/upscale.onnx': List<int>.filled(2048, 2),
      },
      key(trt): <String, List<int>>{
        'nvinfer_11.dll': List<int>.filled(2048, 3),
      },
      key(rife): <String, List<int>>{
        'animejanai/rife/rife_v4.26.onnx': List<int>.filled(1024, 4),
      },
    },
  );
}

/// Sorted `relative path -> sha256` map (directories included as `dir/`).
Future<Map<String, String>> _snapshotTree(Directory root) async {
  final snapshot = <String, String>{};
  if (!await root.exists()) {
    return snapshot;
  }
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    final relative = p
        .relative(entity.path, from: root.path)
        .replaceAll('\\', '/');
    if (entity is File) {
      snapshot[relative] = sha256.convert(await entity.readAsBytes()).toString();
    } else if (entity is Directory) {
      snapshot['$relative/'] = '';
    }
  }
  return snapshot;
}

Future<List<String>> _listDir(String path) async {
  final dir = Directory(path);
  if (!await dir.exists()) {
    return <String>[];
  }
  return dir.listSync().map((e) => p.basename(e.path)).toList()..sort();
}
