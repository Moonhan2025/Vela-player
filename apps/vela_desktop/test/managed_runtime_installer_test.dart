import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/disk_space_probe.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/enhancement_installer_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/seven_zip_extractor.dart';

import 'loopback_download_client.dart';

class _FakeDiskSpaceProbe implements DiskSpaceProbe {
  _FakeDiskSpaceProbe(this.availableBytes);

  int? availableBytes;
  final List<String> queriedPaths = <String>[];

  @override
  Future<int?> queryAvailableBytes(String directoryPath) async {
    queriedPaths.add(directoryPath);
    return availableBytes;
  }
}

class _FakeArchiveExtractor implements ArchiveExtractor {
  _FakeArchiveExtractor({
    this.probeResult = const ArchiveExtractorProbe(
      available: true,
      executablePath: 'tools/7zr.exe',
      sourceLabel: '内置 7zr.exe',
    ),
    Map<String, List<ArchiveEntryInfo>>? entriesByArchive,
    Map<String, Map<String, List<int>>>? filesByArchive,
  }) : entriesByArchive =
           entriesByArchive ?? <String, List<ArchiveEntryInfo>>{},
       filesByArchive = filesByArchive ?? <String, Map<String, List<int>>>{};

  ArchiveExtractorProbe probeResult;
  final Map<String, List<ArchiveEntryInfo>> entriesByArchive;
  final Map<String, Map<String, List<int>>> filesByArchive;

  @override
  Future<ArchiveExtractorProbe> probe() async => probeResult;

  @override
  Future<List<ArchiveEntryInfo>> listEntries(String archivePath) async {
    final key = p.basename(archivePath);
    return entriesByArchive[key] ??
        entriesByArchive[archivePath] ??
        const <ArchiveEntryInfo>[];
  }

  @override
  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required void Function(double fraction) onProgress,
    required DownloadCancelToken cancelToken,
  }) async {
    final key = p.basename(archivePath);
    final entries =
        entriesByArchive[key] ??
        entriesByArchive[archivePath] ??
        const <ArchiveEntryInfo>[];
    for (final entry in entries) {
      if (entry.isLink ||
          !EnhancementDownloadPolicy.isSafeArchiveRelativePath(entry.path)) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.unsafeArchivePath,
          'Unsafe entry: ${entry.path}',
        );
      }
    }
    onProgress(0.5);
    final files =
        filesByArchive[key] ??
        filesByArchive[archivePath] ??
        const <String, List<int>>{};
    for (final entry in files.entries) {
      final outFile = File(p.join(destinationDir, entry.key));
      await outFile.parent.create(recursive: true);
      await outFile.writeAsBytes(entry.value);
    }
    onProgress(1.0);
  }
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_managed_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('defaultManagedAnimeJaNaiConf + AnimeJaNaiQualityEngine', () {
    test('S1, S2, and S3 all resolve deterministically from default conf', () {
      final slots = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(
        EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf(),
      );

      expect(slots.length, 3);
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
    });
  });

  group('SevenZipArchiveExtractor', () {
    test('lookup priority: bundled > VELA_7ZR_BIN > PATH > missing', () async {
      final exeDir = Directory(p.join(tempDir.path, 'app'))..createSync();
      final toolsDir = Directory(p.join(exeDir.path, 'tools'))..createSync();
      final envDir = Directory(p.join(tempDir.path, 'envbin'))..createSync();
      final pathDir = Directory(p.join(tempDir.path, 'pathbin'))..createSync();

      final env7zr = File(p.join(envDir.path, 'custom7zr.exe'))
        ..writeAsBytesSync(<int>[0]);
      final path7z = File(p.join(pathDir.path, '7z.exe'))
        ..writeAsBytesSync(<int>[0]);

      // 3. PATH fallback when bundled and VELA_7ZR_BIN absent
      final pathExtractor = SevenZipArchiveExtractor(
        appExeDirOverride: exeDir.path,
        environmentOverride: <String, String>{'PATH': pathDir.path},
      );
      final pathProbe = await pathExtractor.probe();
      expect(pathProbe.available, isTrue);
      expect(pathProbe.executablePath, path7z.path);

      // 2. VELA_7ZR_BIN beats PATH
      final envExtractor = SevenZipArchiveExtractor(
        appExeDirOverride: exeDir.path,
        environmentOverride: <String, String>{
          'VELA_7ZR_BIN': env7zr.path,
          'PATH': pathDir.path,
        },
      );
      final envProbe = await envExtractor.probe();
      expect(envProbe.available, isTrue);
      expect(envProbe.executablePath, env7zr.path);

      // 1. Bundled <appExeDir>/tools/7zr.exe beats all
      final bundled7zr = File(p.join(toolsDir.path, '7zr.exe'))
        ..writeAsBytesSync(<int>[0]);
      final bundledProbe = await envExtractor.probe();
      expect(bundledProbe.available, isTrue);
      expect(bundledProbe.executablePath, bundled7zr.path);

      // 4. Missing everywhere -> available == false
      final missingExtractor = SevenZipArchiveExtractor(
        appExeDirOverride: p.join(tempDir.path, 'none'),
        environmentOverride: const <String, String>{},
      );
      final missingProbe = await missingExtractor.probe();
      expect(missingProbe.available, isFalse);
    });

    test('parseSltOutput detects Zip-Slip paths and symlinks/hardlinks', () {
      const slt = '''
7-Zip (a) 24.08 (x64)

Scanning the drive for archives:
1 file, 1024 bytes (1 KiB)

Listing archive: C:\\temp\\evil.7z

--
Path = C:\\temp\\evil.7z
Type = 7z

----------
Path = animejanai\\inference\\aji.dll
Size = 100
Attributes = A

Path = ..\\..\\Windows\\System32\\evil.dll
Size = 50
Attributes = A

Path = animejanai\\link.dll
Size = 0
Attributes = LA
Symbolic Link = C:\\Windows\\win.ini
''';
      final entries = SevenZipArchiveExtractor.parseSltOutput(slt);
      expect(entries, hasLength(3));
      expect(
        EnhancementDownloadPolicy.isSafeArchiveRelativePath(entries[0].path),
        isTrue,
      );
      expect(entries[0].isLink, isFalse);
      expect(
        EnhancementDownloadPolicy.isSafeArchiveRelativePath(entries[1].path),
        isFalse,
      );
      expect(entries[2].isLink, isTrue);
    });

    test('parseProgressPercentage extracts -bsp1 percentage', () {
      expect(SevenZipArchiveExtractor.parseProgressPercentage('  42% '), 0.42);
      expect(
        SevenZipArchiveExtractor.parseProgressPercentage(
          '\r 15% \r 88% - a.dll',
        ),
        0.88,
      );
    });
  });

  group('WindowsDiskSpaceProbe', () {
    test(
      'returns positive bytes for existing temp directory on Windows',
      () async {
        const probe = WindowsDiskSpaceProbe();
        final bytes = await probe.queryAvailableBytes(tempDir.path);
        if (Platform.isWindows) {
          expect(bytes, isNotNull);
          expect(bytes!, greaterThan(0));
        }
        expect(await probe.queryAvailableBytes(''), isNull);
      },
    );
  });

  group('ManagedRuntimeStore & EnhancementInstallerService', () {
    Future<
      ({
        HttpServer server,
        EnhancementManifest manifest,
        Map<String, List<int>> archives,
      })
    >
    startManifestServer({
      bool github = false,
      List<String?>? pauseRanges,
    }) async {
      final overlayBytes = utf8.encode('fake-overlay-7z');
      final trtBytes = utf8.encode('fake-trt-7z');
      final rifeBytes = utf8.encode('fake-rife-7z');

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final baseUrl = github
          ? 'https://github.com/the-database/mpv-AnimeJaNai/releases/download/3.12.5'
          : 'http://${server.address.address}:${server.port}';

      final archives = <String, List<int>>{
        '/overlay.7z': overlayBytes,
        '/trt.7z': trtBytes,
        '/rife.7z': rifeBytes,
      };
      server.listen((req) async {
        final data = archives[req.uri.path];
        if (data == null) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        if (pauseRanges != null && req.uri.path == '/overlay.7z') {
          final range = req.headers.value(HttpHeaders.rangeHeader);
          pauseRanges.add(range);
          if (pauseRanges.length == 1) {
            req.response.bufferOutput = false;
            req.response.add(data.sublist(0, 2));
            await req.response.flush();
            return;
          }
          if (range == 'bytes=2-') {
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 2-${data.length - 1}/${data.length}',
            );
            req.response.add(data.sublist(2));
            await req.response.close();
            return;
          }
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.add(data);
        await req.response.close();
      });

      final manifest = EnhancementManifest(
        components: <EnhancementComponent>[
          EnhancementComponent(
            id: EnhancementComponentIds.overlay,
            fileName: 'overlay.7z',
            bundleVersion: EnhancementManifest.upstreamVersion,
            componentVersion: '3.12.5',
            sizeBytes: overlayBytes.length,
            sha256: sha256.convert(overlayBytes).toString(),
            digestStatus: EnhancementDigestStatus.verified,
            license: 'GPL-2.0',
            metadataUrl: 'https://example.test/overlay',
            contentsNote: 'overlay',
            downloadUrl: '$baseUrl/overlay.7z',
            installedBytes: 1024,
            requiredForBase: true,
            archiveLayout: const EnhancementArchiveLayout(verified: true),
          ),
          EnhancementComponent(
            id: EnhancementComponentIds.trtRuntime,
            fileName: 'trt.7z',
            bundleVersion: EnhancementManifest.upstreamVersion,
            componentVersion: '11.4.0.106-cuda13.4',
            sizeBytes: trtBytes.length,
            sha256: sha256.convert(trtBytes).toString(),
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
            sizeBytes: rifeBytes.length,
            sha256: sha256.convert(rifeBytes).toString(),
            digestStatus: EnhancementDigestStatus.verified,
            license: 'unresolved',
            metadataUrl: 'https://example.test/rife',
            contentsNote: 'rife',
            downloadUrl: '$baseUrl/rife.7z',
            installedBytes: 4096,
            requiredForBase: false,
            archiveLayout: const EnhancementArchiveLayout(verified: true),
          ),
        ],
      );
      return (server: server, manifest: manifest, archives: archives);
    }

    _FakeArchiveExtractor buildValidFakeExtractor(
      EnhancementManifest manifest,
    ) {
      final downloader = EnhancementDownloader(
        cacheDir: p.join(tempDir.path, 'cache'),
      );
      final overlayKey = p.basename(
        downloader.finalArchivePath(
          manifest.componentById(EnhancementComponentIds.overlay)!,
        ),
      );
      final trtKey = p.basename(
        downloader.finalArchivePath(
          manifest.componentById(EnhancementComponentIds.trtRuntime)!,
        ),
      );
      final rifeKey = p.basename(
        downloader.finalArchivePath(
          manifest.componentById(EnhancementComponentIds.rife)!,
        ),
      );

      return _FakeArchiveExtractor(
        entriesByArchive: <String, List<ArchiveEntryInfo>>{
          overlayKey: const <ArchiveEntryInfo>[
            ArchiveEntryInfo(path: 'animejanai/inference/aji.dll'),
            ArchiveEntryInfo(path: 'animejanai/onnx/upscale.onnx'),
          ],
          trtKey: const <ArchiveEntryInfo>[
            ArchiveEntryInfo(path: 'nvinfer_11.dll'),
          ],
          rifeKey: const <ArchiveEntryInfo>[
            ArchiveEntryInfo(path: 'animejanai/rife/rife_v4.26.onnx'),
          ],
        },
        filesByArchive: <String, Map<String, List<int>>>{
          overlayKey: <String, List<int>>{
            'animejanai/inference/aji.dll': List<int>.filled(4096, 1),
            'animejanai/onnx/upscale.onnx': List<int>.filled(4096, 2),
          },
          trtKey: <String, List<int>>{
            'nvinfer_11.dll': List<int>.filled(4096, 3),
          },
          rifeKey: <String, List<int>>{
            'animejanai/rife/rife_v4.26.onnx': List<int>.filled(4096, 4),
          },
        },
      );
    }

    for (final target in ['same', 'official', 'changed']) {
      test(
        'installer.pause then installer.resume with $target source',
        () async {
          final ranges = <String?>[];
          final srv = await startManifestServer(
            github: true,
            pauseRanges: ranges,
          );
          final prefs = AppSettingsStore(persistToDisk: false);
          await prefs.setDownloadSourcePreferences(
            DownloadSourcePreferences(
              customMirrorPrefix: 'https://first.example.org/',
            ),
          );
          final seen = <Uri>[];
          final store = ManagedRuntimeStore(
            rootDir: p.join(tempDir.path, 'resume'),
          );
          final downloader = EnhancementDownloader(
            cacheDir: store.cacheDir,
            progressMinBytes: 1,
            httpClientFactory: () =>
                LoopbackDownloadClient(srv.server, seen.add),
          );
          final installer = EnhancementInstallerService(
            store: store,
            manifest: srv.manifest,
            readDownloadSource: () => prefs.downloadSourcePreferences,
            downloader: downloader,
            extractor: buildValidFakeExtractor(srv.manifest),
            diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
          );
          addTearDown(installer.dispose);
          void pauseAfterProgress() {
            final state = installer.downloadState.value;
            if (state.canPause && state.receivedBytes == 2) {
              unawaited(installer.pause());
            }
          }

          installer.downloadState.addListener(pauseAfterProgress);
          await installer
              .startInstall(includeRife: false)
              .timeout(const Duration(seconds: 5));
          installer.downloadState.removeListener(pauseAfterProgress);
          expect(installer.downloadState.value.canResume, isTrue);
          final overlay = srv.manifest.componentById(
            EnhancementComponentIds.overlay,
          )!;
          expect(await File(downloader.partArchivePath(overlay)).length(), 2);
          if (target == 'official') {
            await prefs.setDownloadSourcePreferences(
              DownloadSourcePreferences(
                mode: DownloadSourceMode.officialDirect,
              ),
            );
          } else if (target == 'changed') {
            await prefs.setDownloadSourcePreferences(
              DownloadSourcePreferences(
                customMirrorPrefix: 'https://second.example.org/',
              ),
            );
          }
          await installer.resume();
          expect(
            installer.downloadState.value.phase,
            EnhancementDownloadPhase.completed,
          );
          final host = switch (target) {
            'official' => 'github.com',
            'changed' => 'second.example.org',
            _ => 'first.example.org',
          };
          expect(seen.map((uri) => uri.host), [
            'first.example.org',
            host,
            host,
          ]);
          expect(ranges, [null, target == 'same' ? 'bytes=2-' : null]);
        },
      );
    }

    test('full, base and RIFE tasks share settings but freeze each active transfer', () async {
      final srv = await startManifestServer(github: true);
      final prefs = AppSettingsStore(persistToDisk: false);
      final seen = <Uri>[];
      final direct = DownloadSourcePreferences(
        mode: DownloadSourceMode.officialDirect,
      );
      await prefs.setDownloadSourcePreferences(
        DownloadSourcePreferences(
          customMirrorPrefix: 'https://edge.example.org/fast',
        ),
      );
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'routed'),
      );
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        readDownloadSource: () => prefs.downloadSourcePreferences,
        downloader: EnhancementDownloader(
          cacheDir: store.cacheDir,
          httpClientFactory: () => LoopbackDownloadClient(srv.server, (url) {
            seen.add(url);
            if (seen.length == 1) prefs.setDownloadSourcePreferences(direct);
          }),
        ),
        extractor: buildValidFakeExtractor(srv.manifest),
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);
      await installer.startInstall(includeRife: true);
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      expect(seen, hasLength(3));
      expect(seen.map((uri) => uri.host), everyElement('edge.example.org'));
      expect(
        installer.downloadState.value.components.map((c) => c.source),
        everyElement(DownloadHitSource.mirror),
      );
      seen.clear();
      await installer.startInstall(includeRife: false);
      expect(seen.map((uri) => uri.host), ['github.com', 'github.com']);
      expect(
        installer.downloadState.value.components.map((c) => c.source),
        everyElement(DownloadHitSource.officialDirect),
      );
      await prefs.setDownloadSourcePreferences(
        DownloadSourcePreferences.defaults,
      );
      await installer.installRifeAddon();
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      expect(seen.last.host, 'gh-proxy.com');
      expect(seen.last.pathSegments.last, 'rife.7z');
      expect(
        installer.downloadState.value.components.single.source,
        DownloadHitSource.mirror,
      );
    });

    test('failed index publication leaves the previous active release usable after restart', () async {
      final srv = await startManifestServer();
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'publication'),
      );
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: buildValidFakeExtractor(srv.manifest),
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);
      await installer.startInstall(includeRife: false);
      final original = store.activeReleasePath!;
      final previous = await File(store.indexPath).readAsString();
      final blockedTemp = Directory('${store.indexPath}.tmp');
      await blockedTemp.create();
      await installer.installRifeAddon();
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.failed,
      );
      expect(store.activeReleasePath, original);
      expect(await File(store.indexPath).readAsString(), previous);
      expect(await Directory(store.releasesRootDir).list().length, 1);
      final reopened = ManagedRuntimeStore(rootDir: store.rootDir);
      await reopened.load();
      expect(reopened.activeReleasePath, original);
      expect((await reopened.inspectActiveRelease())!.ajiDllPresent, isTrue);
      await blockedTemp.delete();
      await installer.installRifeAddon();
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      expect(store.activeReleasePath, isNot(original));
    });

    for (final phase in [
      EnhancementDownloadPhase.inspecting,
      EnhancementDownloadPhase.activating,
    ]) {
      test(
        'cancelling before commit in $phase leaves the old runtime active',
        () async {
          final srv = await startManifestServer();
          final store = ManagedRuntimeStore(
            rootDir: p.join(tempDir.path, 'cancel'),
          );
          final installer = EnhancementInstallerService(
            store: store,
            manifest: srv.manifest,
            extractor: buildValidFakeExtractor(srv.manifest),
            diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
          );
          addTearDown(installer.dispose);
          await installer.startInstall(includeRife: false);
          final original = store.activeReleasePath!;
          installer.downloadState.addListener(() {
            if (installer.downloadState.value.phase == phase) {
              unawaited(installer.cancel());
            }
          });
          await installer.installRifeAddon();
          expect(
            installer.downloadState.value.phase,
            EnhancementDownloadPhase.cancelled,
          );
          expect(store.activeReleasePath, original);
          expect(await Directory(store.releasesRootDir).list().length, 1);
          expect(await Directory(store.stagingRootDir).list().isEmpty, isTrue);
        },
      );
    }

    test(
      'a rejected runtime switch restores the previous index before cleanup',
      () async {
        final srv = await startManifestServer();
        final store = ManagedRuntimeStore(
          rootDir: p.join(tempDir.path, 'switch'),
        );
        var reject = false;
        final installer = EnhancementInstallerService(
          store: store,
          manifest: srv.manifest,
          extractor: buildValidFakeExtractor(srv.manifest),
          diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
          onInstallActivated: () async {
            if (reject) throw StateError('mock runtime switch failure');
          },
        );
        addTearDown(installer.dispose);
        await installer.startInstall(includeRife: false);
        final original = store.activeReleasePath!;
        reject = true;
        await installer.installRifeAddon();
        expect(
          installer.downloadState.value.phase,
          EnhancementDownloadPhase.failed,
        );
        expect(store.activeReleasePath, original);
        final reopened = ManagedRuntimeStore(rootDir: store.rootDir);
        await reopened.load();
        expect(reopened.activeReleasePath, original);
        expect(reopened.index.pendingCleanupIds, isEmpty);
        expect((await reopened.inspectActiveRelease())!.ajiDllPresent, isTrue);
      },
    );

    test('official managed defaults reject damaged nonempty P and unrelated models', () async {
      final srv = await startManifestServer();
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'tamper'),
      );
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: buildValidFakeExtractor(srv.manifest),
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);
      await installer.startInstall(includeRife: false);
      final record = store.index.activeRelease!;
      final official = EnhancementManifest.official;
      await store.save(
        ManagedRuntimeIndex(
          schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
          activeInstallId: record.installId,
          releases: [
            ManagedRuntimeReleaseRecord(
              installId: record.installId,
              installedAtIso: record.installedAtIso,
              bundleVersion: official.upstreamVersion,
              componentIds: record.componentIds,
              componentSha256s: {
                for (final id in record.componentIds)
                  id: official.componentById(id)!.sha256!,
              },
            ),
          ],
          pendingCleanupIds: const [],
        ),
      );
      final runtime = p.join(store.activeReleasePath!, 'animejanai');
      final name = EnhancementDownloadPolicy.defaultUpscaleModelName;
      final file = File(p.join(runtime, 'onnx', '$name.onnx'));
      await file.writeAsBytes(List<int>.filled(740318, 1));
      final damaged = (await store.inspectActiveRelease())!;
      expect(damaged.upscaleModelPresent, isFalse);
      expect(damaged.defaultModelsDamaged, isTrue);
      expect(damaged.verifiedManagedPerformance, isFalse);
      expect(damaged.verifiedManagedBalanced, isFalse);
      expect(
        (await installer.refreshState()).kind,
        ManagedRuntimeStateKind.corrupted,
      );
      await file.delete();
      expect(
        (await store.inspectActiveRelease())!.upscaleModelPresent,
        isFalse,
      );
      final conf = File(p.join(runtime, 'animejanai.conf'));
      await conf.writeAsString(
        (await conf.readAsString())
            .replaceAll(name, 'upscale')
            .replaceAll(EnhancementDownloadPolicy.balancedModelName, 'upscale'),
      );
      expect((await store.inspectActiveRelease())!.upscaleModelPresent, isTrue);
    });

    test(
      'double start before initialization reserves a single install',
      () async {
        final srv = await startManifestServer();
        final probe = _FakeDiskSpaceProbe(0);
        final service = EnhancementInstallerService(
          store: ManagedRuntimeStore(rootDir: p.join(tempDir.path, 'single')),
          manifest: srv.manifest,
          extractor: buildValidFakeExtractor(srv.manifest),
          diskSpaceProbe: probe,
        );
        addTearDown(service.dispose);
        await Future.wait([
          service.startInstall(includeRife: false),
          service.startInstall(includeRife: true),
        ]);
        expect(probe.queriedPaths, hasLength(1));
        expect(
          service.downloadState.value.profile,
          EnhancementInstallProfile.baseOnly,
        );
      },
    );

    test('base install normalizes metadata, cleans cache, and incremental RIFE clones safely with deferred DLL cleanup', () async {
      final srv = await startManifestServer();
      final extractor = buildValidFakeExtractor(srv.manifest);
      final rootDir = p.join(tempDir.path, 'enhancement_runtime');

      // Simulate Windows DLL lock on the old release during the first sweep.
      var lockedIds = <String>{};
      final store = ManagedRuntimeStore(
        rootDir: rootDir,
        deleteDirectory: (dir) async {
          final name = p.basename(dir.path);
          if (lockedIds.contains(name)) {
            throw FileSystemException('Locked DLL', dir.path);
          }
          await dir.delete(recursive: true);
        },
      );
      final probe = _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024);
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: extractor,
        diskSpaceProbe: probe,
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      expect(
        installer.runtimeState.value.kind,
        ManagedRuntimeStateKind.installedBaseOnly,
      );
      expect(installer.runtimeState.value.hasBase, isTrue);
      expect(installer.runtimeState.value.hasRife, isFalse);

      final baseReleaseId = store.index.activeInstallId;
      final baseReleasePath = store.activeReleasePath!;
      // Canonical metadata generated in release dir:
      final ajiRuntimeJson = jsonDecode(
        File(
          p.join(
            baseReleasePath,
            'animejanai',
            'inference',
            'aji-runtime.json',
          ),
        ).readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(ajiRuntimeJson['format'], 1);
      expect(
        ajiRuntimeJson['trt'],
        EnhancementInstallerService.canonicalTrtRelativePath,
      );
      // Relative trt path must resolve inside the moved release dir.
      final resolvedTrtDir = p.normalize(
        p.join(
          baseReleasePath,
          'animejanai',
          'inference',
          ajiRuntimeJson['trt'] as String,
        ),
      );
      expect(
        File(p.join(resolvedTrtDir, 'nvinfer_11.dll')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(baseReleasePath, 'animejanai', 'runtime', 'store.json'))
            .readAsStringSync(),
        contains('"format": 1'),
      );
      expect(
        File(p.join(baseReleasePath, 'animejanai', 'animejanai.conf'))
            .existsSync(),
        isTrue,
      );
      // Consumed cache files were auto-cleaned.
      expect(Directory(store.cacheDir).listSync(), isEmpty);

      // Lock the old release dir so incremental RIFE must defer its cleanup.
      lockedIds = <String>{baseReleaseId};
      await installer.installRifeAddon();

      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.completed,
      );
      expect(
        installer.runtimeState.value.kind,
        ManagedRuntimeStateKind.installedFull,
      );
      expect(installer.runtimeState.value.hasRife, isTrue);
      expect(installer.runtimeState.value.hasPendingCleanup, isTrue);
      expect(store.index.pendingCleanupIds, contains(baseReleaseId));
      expect(store.index.activeInstallId, isNot(baseReleaseId));

      // Verify incremental RIFE passed baseReleaseCopyBytes (> 0) into preflight.
      final baseCopyBytes = await store.computeActiveReleaseBytes();
      expect(baseCopyBytes, greaterThan(0));
      expect(
        installer.downloadState.value.requiredDiskBytes,
        greaterThan(EnhancementDownloadPolicy.safetyMarginBytes),
      );

      // Next cold start unlocks and sweeps pendingCleanupIds silently.
      lockedIds = <String>{};
      final reloadedStore = ManagedRuntimeStore(rootDir: rootDir);
      await reloadedStore.load();
      expect(reloadedStore.index.pendingCleanupIds, isEmpty);
      expect(Directory(baseReleasePath).existsSync(), isFalse);
      expect(Directory(reloadedStore.activeReleasePath!).existsSync(), isTrue);
    });

    test(
      'insufficientDiskSpace accounts for baseReleaseCopyBytes on RIFE add-on',
      () async {
        final srv = await startManifestServer();
        final extractor = buildValidFakeExtractor(srv.manifest);
        final rootDir = p.join(tempDir.path, 'rife_space');
        final store = ManagedRuntimeStore(rootDir: rootDir);
        final probe = _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024);
        final installer = EnhancementInstallerService(
          store: store,
          manifest: srv.manifest,
          extractor: extractor,
          diskSpaceProbe: probe,
        );
        addTearDown(installer.dispose);

        await installer.startInstall(includeRife: false);
        final oldBytes = await store.computeActiveReleaseBytes();
        final rifeOnlyNeed =
            EnhancementDownloadPolicy.estimateRequiredDiskBytes(
              <EnhancementComponent>[
                srv.manifest.componentById(EnhancementComponentIds.rife)!,
              ],
              baseReleaseCopyBytes: 0,
            );
        // Give enough space if baseReleaseCopyBytes were 0, but NOT enough once
        // baseReleaseCopyBytes is included!
        probe.availableBytes = rifeOnlyNeed + (oldBytes ~/ 2);
        expect(oldBytes, greaterThan(100));

        await installer.installRifeAddon();
        expect(
          installer.downloadState.value.phase,
          EnhancementDownloadPhase.failed,
        );
        expect(
          installer.downloadState.value.errorCode,
          EnhancementDownloadErrorCode.insufficientDiskSpace,
        );
        expect(
          installer.downloadState.value.requiredDiskBytes,
          greaterThan(probe.availableBytes!),
        );
      },
    );

    test('missing extractor fails open with extractorMissing', () async {
      final srv = await startManifestServer();
      final extractor = _FakeArchiveExtractor(
        probeResult: const ArchiveExtractorProbe(
          available: false,
          error: '7zr missing',
        ),
      );
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'no_7zr_store'),
      );
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: extractor,
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.failed,
      );
      expect(
        installer.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.extractorMissing,
      );
      expect(installer.runtimeState.value.extractorAvailable, isFalse);
    });

    test(
      'Zip-Slip rejection cleans staging and leaves active release untouched',
      () async {
        final srv = await startManifestServer();
        final extractor = buildValidFakeExtractor(srv.manifest);
        final downloader = EnhancementDownloader(
          cacheDir: p.join(tempDir.path, 'cache'),
        );
        final overlayKey = p.basename(
          downloader.finalArchivePath(
            srv.manifest.componentById(EnhancementComponentIds.overlay)!,
          ),
        );
        extractor.entriesByArchive[overlayKey] = const <ArchiveEntryInfo>[
          ArchiveEntryInfo(path: '../escape/evil.dll'),
        ];

        final store = ManagedRuntimeStore(
          rootDir: p.join(tempDir.path, 'zipslip_store'),
        );
        final installer = EnhancementInstallerService(
          store: store,
          manifest: srv.manifest,
          extractor: extractor,
          diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
        );
        addTearDown(installer.dispose);

        await installer.startInstall(includeRife: false);
        expect(
          installer.downloadState.value.phase,
          EnhancementDownloadPhase.failed,
        );
        expect(
          installer.downloadState.value.errorCode,
          EnhancementDownloadErrorCode.unsafeArchivePath,
        );
        expect(store.index.activeInstallId, isEmpty);
        expect(Directory(store.stagingRootDir).listSync(), isEmpty);
      },
    );

    test(
      'staging activation retries transient Windows sharing rename failures',
      () async {
        if (!Platform.isWindows) return;
        final srv = await startManifestServer();
        final store = ManagedRuntimeStore(
          rootDir: p.join(tempDir.path, 'rename_retry'),
        );
        var attempts = 0;
        final installer = EnhancementInstallerService(
          store: store,
          manifest: srv.manifest,
          extractor: buildValidFakeExtractor(srv.manifest),
          diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
          renameDirectory: (Directory source, String destination) async {
            attempts++;
            if (attempts <= 2) {
              throw FileSystemException(
                'Rename failed',
                source.path,
                const OSError('Access denied', 5),
              );
            }
            await source.rename(destination);
          },
        );
        addTearDown(installer.dispose);

        await installer.startInstall(includeRife: false);

        expect(attempts, 3);
        expect(
          installer.downloadState.value.phase,
          EnhancementDownloadPhase.completed,
        );
        expect(
          installer.runtimeState.value.kind,
          ManagedRuntimeStateKind.installedBaseOnly,
        );
        expect(await Directory(store.stagingRootDir).list().isEmpty, isTrue);
        expect(Directory(store.releasesRootDir).listSync(), hasLength(1));
      },
    );

    test('persistent transient rename failures stop at the bound and clean staging', () async {
      if (!Platform.isWindows) return;
      final srv = await startManifestServer();
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'rename_bound'),
      );
      var attempts = 0;
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: buildValidFakeExtractor(srv.manifest),
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
        renameDirectory: (Directory source, String destination) async {
          attempts++;
          throw FileSystemException(
            'Rename failed',
            source.path,
            const OSError('Access denied', 5),
          );
        },
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);

      expect(attempts, 9);
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.failed,
      );
      expect(
        installer.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.unknown,
      );
      expect(
        installer.downloadState.value.errorMessage,
        contains('FileSystemException'),
      );
      expect(store.index.activeInstallId, isEmpty);
      expect(await Directory(store.stagingRootDir).list().isEmpty, isTrue);
    });

    test('activation never overwrites an existing release directory', () async {
      if (!Platform.isWindows) return;
      final srv = await startManifestServer();
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'rename_exists'),
      );
      var attempts = 0;
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: buildValidFakeExtractor(srv.manifest),
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
        renameDirectory: (Directory source, String destination) async {
          attempts++;
          await Directory(destination).create(recursive: true);
          await File(p.join(destination, 'sentinel.txt')).writeAsString('keep');
          throw FileSystemException(
            'Rename failed',
            source.path,
            const OSError('Access denied', 5),
          );
        },
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);

      expect(attempts, 1);
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.failed,
      );
      expect(store.index.activeInstallId, isEmpty);
      final releases = Directory(store.releasesRootDir).listSync();
      expect(releases, hasLength(1));
      expect(
        File(p.join((releases.single as Directory).path, 'sentinel.txt'))
            .readAsStringSync(),
        'keep',
      );
      expect(await Directory(store.stagingRootDir).list().isEmpty, isTrue);
    });

    test(
      'cancelling during a staging rename retry stops immediately',
      () async {
        if (!Platform.isWindows) return;
        final srv = await startManifestServer();
        final store = ManagedRuntimeStore(
          rootDir: p.join(tempDir.path, 'rename_cancel'),
        );
        late EnhancementInstallerService installer;
        var attempts = 0;
        installer = EnhancementInstallerService(
          store: store,
          manifest: srv.manifest,
          extractor: buildValidFakeExtractor(srv.manifest),
          diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
          renameDirectory: (Directory source, String destination) async {
            attempts++;
            if (attempts == 1) {
              Timer(const Duration(milliseconds: 5), () {
                unawaited(installer.cancel());
              });
              throw FileSystemException(
                'Rename failed',
                source.path,
                const OSError('Access denied', 5),
              );
            }
            await source.rename(destination);
          },
        );
        addTearDown(installer.dispose);

        await installer.startInstall(includeRife: false);

        expect(attempts, 1);
        expect(
          installer.downloadState.value.phase,
          EnhancementDownloadPhase.cancelled,
        );
        expect(
          installer.downloadState.value.errorCode,
          EnhancementDownloadErrorCode.cancelled,
        );
        expect(store.index.activeInstallId, isEmpty);
        expect(await Directory(store.stagingRootDir).list().isEmpty, isTrue);
      },
    );

    test('non-retryable rename errors fail without retry', () async {
      final srv = await startManifestServer();
      final store = ManagedRuntimeStore(
        rootDir: p.join(tempDir.path, 'rename_nonretry'),
      );
      var attempts = 0;
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        extractor: buildValidFakeExtractor(srv.manifest),
        diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
        renameDirectory: (Directory source, String destination) async {
          attempts++;
          throw FileSystemException(
            'Rename failed',
            source.path,
            const OSError('Path not found', 3),
          );
        },
      );
      addTearDown(installer.dispose);

      await installer.startInstall(includeRife: false);

      expect(attempts, 1);
      expect(
        installer.downloadState.value.phase,
        EnhancementDownloadPhase.failed,
      );
      expect(store.index.activeInstallId, isEmpty);
      expect(await Directory(store.stagingRootDir).list().isEmpty, isTrue);
    });
  });
}
