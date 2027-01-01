import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('EnhancementManifest M5b download metadata', () {
    test('populates verified 3.12.5 downloadUrl, installedBytes, requiredForBase and archiveLayout', () {
      final manifest = EnhancementManifest.official;
      final overlay = manifest.componentById(EnhancementComponentIds.overlay)!;
      final trt = manifest.componentById(EnhancementComponentIds.trtRuntime)!;
      final rife = manifest.componentById(EnhancementComponentIds.rife)!;

      expect(
        overlay.downloadUrl,
        'https://github.com/the-database/mpv-AnimeJaNai/releases/download/3.12.5/mpv-upscale-2x_animejanai-overlay-3.12.5.7z',
      );
      expect(overlay.hasDownloadUrl, isTrue);
      expect(overlay.installedBytes, isNull);
      expect(overlay.requiredForBase, isTrue);
      expect(overlay.archiveLayout.targetSubdir, '');
      expect(overlay.archiveLayout.stripLeadingPrefix, '');
      expect(overlay.archiveLayout.verified, isTrue);
      expect(overlay.license, 'GPL-2.0');

      expect(
        trt.downloadUrl,
        'https://github.com/the-database/animejanai-inference/releases/download/runtime-2/trt-runtime-windows-x64.7z',
      );
      expect(trt.hasDownloadUrl, isTrue);
      expect(trt.installedBytes, 444617063);
      expect(trt.requiredForBase, isTrue);
      expect(
        trt.archiveLayout.targetSubdir,
        'animejanai/runtime/packs/trt-runtime/11.4.0.106-cuda13.4',
      );
      expect(trt.archiveLayout.stripLeadingPrefix, '');
      expect(trt.archiveLayout.verified, isTrue);
      expect(trt.license, 'unresolved');

      expect(
        rife.downloadUrl,
        'https://github.com/the-database/mpv-AnimeJaNai/releases/download/3.12.5/component-rife.7z',
      );
      expect(rife.hasDownloadUrl, isTrue);
      expect(rife.installedBytes, 506592135);
      expect(rife.requiredForBase, isFalse);
      expect(rife.archiveLayout.targetSubdir, '');
      expect(rife.archiveLayout.stripLeadingPrefix, '');
      expect(rife.archiveLayout.verified, isTrue);
      expect(rife.license, 'unresolved');
      expect(
        rife.contentsNote,
        'RIFE 4.7–4.26 FP16 ONNX 模型包（含 rife_v4.26.onnx）',
      );
    });

    test('default component keeps optional M5b fields safe', () {
      const custom = EnhancementComponent(
        id: 'custom',
        fileName: 'custom.7z',
        bundleVersion: '3.12.5',
        componentVersion: '',
        sizeBytes: null,
        sha256: null,
        digestStatus: EnhancementDigestStatus.unresolved,
        license: 'unresolved',
        metadataUrl: 'https://example.invalid',
        contentsNote: 'custom',
      );
      expect(custom.hasDownloadUrl, isFalse);
      expect(custom.installedBytes, isNull);
      expect(custom.requiredForBase, isFalse);
      expect(custom.archiveLayout.verified, isFalse);
    });
  });

  group('EnhancementPreferences v1/v2 compatibility', () {
    test('infers runtimeSource from byorRoot in constructor and v1 JSON', () {
      const noByor = EnhancementPreferences(
        enabled: false,
        preset: EnhancementPreset.s0Passthrough,
        byorRoot: '',
      );
      const withByor = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s2AjiBalanced,
        byorRoot: 'D:/BYOR',
      );
      expect(noByor.runtimeSource, EnhancementRuntimeSource.none);
      expect(withByor.runtimeSource, EnhancementRuntimeSource.byor);

      final v1WithByor = EnhancementPreferences.fromJson(<String, Object?>{
        'schemaVersion': 1,
        'enabled': true,
        'preset': 's1UpscaleRife',
        'byorRoot': 'D:/BYOR',
      })!;
      expect(v1WithByor.runtimeSource, EnhancementRuntimeSource.byor);
      expect(v1WithByor.proxyOverride, '');

      final v1WithoutByor = EnhancementPreferences.fromJson(<String, Object?>{
        'schemaVersion': 1,
        'enabled': false,
        'preset': 's0Passthrough',
        'byorRoot': '   ',
      })!;
      expect(v1WithoutByor.runtimeSource, EnhancementRuntimeSource.none);
    });

    test('round-trips v2 fields and tolerates invalid runtimeSource/proxyOverride', () {
      const managed = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s2AjiBalanced,
        byorRoot: '',
        runtimeSource: EnhancementRuntimeSource.managed,
        proxyOverride: 'http://127.0.0.1:7890',
      );
      final restored = EnhancementPreferences.fromJson(
        jsonDecode(jsonEncode(managed.toJson())),
      )!;
      expect(restored.runtimeSource, EnhancementRuntimeSource.managed);
      expect(restored.proxyOverride, 'http://127.0.0.1:7890');

      final fallback = EnhancementPreferences.fromJson(<String, Object?>{
        'schemaVersion': 2,
        'enabled': true,
        'preset': 's2AjiBalanced',
        'byorRoot': 'D:/BYOR',
        'runtimeSource': 'unknown_source',
        'proxyOverride': 12345,
      })!;
      expect(fallback.runtimeSource, EnhancementRuntimeSource.byor);
      expect(fallback.proxyOverride, '');

      final fallbackEmpty = EnhancementPreferences.fromJson(<String, Object?>{
        'runtimeSource': 99,
        'proxyOverride': false,
      })!;
      expect(fallbackEmpty.runtimeSource, EnhancementRuntimeSource.none);
      expect(fallbackEmpty.proxyOverride, '');
    });

    test('copyWith updates requested fields and preserves others', () {
      const base = EnhancementPreferences(
        enabled: false,
        preset: EnhancementPreset.s0Passthrough,
        byorRoot: '',
        runtimeSource: EnhancementRuntimeSource.managed,
        proxyOverride: 'http://127.0.0.1:8080',
      );
      final updated = base.copyWith(
        enabled: true,
        preset: EnhancementPreset.s1UpscaleRife,
      );
      expect(updated.enabled, isTrue);
      expect(updated.preset, EnhancementPreset.s1UpscaleRife);
      expect(updated.runtimeSource, EnhancementRuntimeSource.managed);
      expect(updated.proxyOverride, 'http://127.0.0.1:8080');

      final switchedToByor = EnhancementPreferences.defaults.copyWith(
        byorRoot: 'D:/BYOR',
      );
      expect(switchedToByor.runtimeSource, EnhancementRuntimeSource.byor);
    });
  });

  group('EnhancementDownloadTaskState and progress', () {
    test('downloadFraction clamps cleanly including zero/negative totalBytes', () {
      const zeroTotal = EnhancementComponentProgress(
        componentId: 'a',
        fileName: 'a.7z',
        phase: EnhancementDownloadPhase.downloading,
        receivedBytes: 100,
        totalBytes: 0,
      );
      const half = EnhancementComponentProgress(
        componentId: 'a',
        fileName: 'a.7z',
        phase: EnhancementDownloadPhase.downloading,
        receivedBytes: 50,
        totalBytes: 100,
      );
      const overflow = EnhancementComponentProgress(
        componentId: 'a',
        fileName: 'a.7z',
        phase: EnhancementDownloadPhase.downloading,
        receivedBytes: 150,
        totalBytes: 100,
      );
      expect(zeroTotal.downloadFraction, 0.0);
      expect(half.downloadFraction, 0.5);
      expect(overflow.downloadFraction, 1.0);
    });

    test('task state capability flags match phase lifecycle', () {
      expect(EnhancementDownloadTaskState.idle.isRunning, isFalse);
      expect(EnhancementDownloadTaskState.idle.canPause, isFalse);
      expect(EnhancementDownloadTaskState.idle.canResume, isFalse);
      expect(EnhancementDownloadTaskState.idle.canCancel, isFalse);
      expect(EnhancementDownloadTaskState.idle.overallDownloadFraction, 0.0);

      const downloading = EnhancementDownloadTaskState(
        phase: EnhancementDownloadPhase.downloading,
        receivedBytes: 250,
        totalBytes: 1000,
      );
      expect(downloading.isRunning, isTrue);
      expect(downloading.canPause, isTrue);
      expect(downloading.canResume, isFalse);
      expect(downloading.canCancel, isTrue);
      expect(downloading.overallDownloadFraction, 0.25);

      const paused = EnhancementDownloadTaskState(
        phase: EnhancementDownloadPhase.paused,
      );
      expect(paused.isRunning, isFalse);
      expect(paused.canPause, isFalse);
      expect(paused.canResume, isTrue);
      expect(paused.canCancel, isTrue);

      const extracting = EnhancementDownloadTaskState(
        phase: EnhancementDownloadPhase.extracting,
      );
      expect(extracting.isRunning, isTrue);
      expect(extracting.canPause, isFalse);
      expect(extracting.canResume, isFalse);
      expect(extracting.canCancel, isTrue);

      const completed = EnhancementDownloadTaskState(
        phase: EnhancementDownloadPhase.completed,
      );
      expect(completed.isRunning, isFalse);
      expect(completed.canCancel, isFalse);
    });
  });

  group('EnhancementDownloadPolicy', () {
    test('selectComponents resolves baseOnly, fullWithRife and rifeAddonOnly', () {
      final manifest = EnhancementManifest.official;

      final base = EnhancementDownloadPolicy.selectComponents(
        manifest: manifest,
        profile: EnhancementInstallProfile.baseOnly,
      );
      expect(base.map((c) => c.id), <String>[
        EnhancementComponentIds.overlay,
        EnhancementComponentIds.trtRuntime,
      ]);

      final full = EnhancementDownloadPolicy.selectComponents(
        manifest: manifest,
        profile: EnhancementInstallProfile.fullWithRife,
      );
      expect(full.map((c) => c.id), <String>[
        EnhancementComponentIds.overlay,
        EnhancementComponentIds.trtRuntime,
        EnhancementComponentIds.rife,
      ]);

      final rifeOnly = EnhancementDownloadPolicy.selectComponents(
        manifest: manifest,
        profile: EnhancementInstallProfile.rifeAddonOnly,
      );
      expect(rifeOnly.map((c) => c.id), <String>[
        EnhancementComponentIds.rife,
      ]);
    });

    test('estimateRequiredDiskBytes uses installedBytes, multiplier, part files and copy overhead', () {
      final manifest = EnhancementManifest.official;
      final baseComponents = EnhancementDownloadPolicy.selectComponents(
        manifest: manifest,
        profile: EnhancementInstallProfile.baseOnly,
      );

      final overlay = manifest.componentById(EnhancementComponentIds.overlay)!;
      final trt = manifest.componentById(EnhancementComponentIds.trtRuntime)!;
      final rife = manifest.componentById(EnhancementComponentIds.rife)!;

      final expectedBase =
          overlay.sizeBytes! +
          overlay.sizeBytes! * EnhancementDownloadPolicy.extractionMultiplier +
          trt.sizeBytes! +
          trt.installedBytes! +
          EnhancementDownloadPolicy.safetyMarginBytes;

      expect(
        EnhancementDownloadPolicy.estimateRequiredDiskBytes(baseComponents),
        expectedBase,
      );

      final withPartial = EnhancementDownloadPolicy.estimateRequiredDiskBytes(
        baseComponents,
        existingPartBytes: <String, int>{
          EnhancementComponentIds.overlay: 50000000,
          EnhancementComponentIds.trtRuntime: trt.sizeBytes! + 9999,
        },
      );
      expect(
        withPartial,
        (overlay.sizeBytes! - 50000000) +
            overlay.sizeBytes! * EnhancementDownloadPolicy.extractionMultiplier +
            0 +
            trt.installedBytes! +
            EnhancementDownloadPolicy.safetyMarginBytes,
      );

      final rifeIncremental =
          EnhancementDownloadPolicy.estimateRequiredDiskBytes(
            <EnhancementComponent>[rife],
            baseReleaseCopyBytes: 650000000,
          );
      expect(
        rifeIncremental,
        rife.sizeBytes! +
            rife.installedBytes! +
            650000000 +
            EnhancementDownloadPolicy.safetyMarginBytes,
      );

      expect(
        EnhancementDownloadPolicy.estimateRequiredDiskBytes(
          const <EnhancementComponent>[],
          baseReleaseCopyBytes: -100,
        ),
        EnhancementDownloadPolicy.safetyMarginBytes,
      );
    });

    test('isSafeArchiveRelativePath accepts valid nested paths and rejects unsafe paths', () {
      expect(
        EnhancementDownloadPolicy.isSafeArchiveRelativePath(
          'animejanai/inference/aji.dll',
        ),
        isTrue,
      );
      expect(
        EnhancementDownloadPolicy.isSafeArchiveRelativePath(
          r'animejanai\onnx\2x_AnimeJaNai_HD_V3.1_Balanced.onnx',
        ),
        isTrue,
      );
      expect(
        EnhancementDownloadPolicy.isSafeArchiveRelativePath(
          'animejanai/console.log',
        ),
        isTrue,
      );

      final unsafe = <String>[
        '',
        '   ',
        '../evil.dll',
        'animejanai/../../evil.dll',
        './evil.dll',
        'animejanai/./evil.dll',
        '/abs/path.dll',
        r'\abs\path.dll',
        r'C:\Windows\System32\cmd.exe',
        'D:relative.dll',
        r'\\server\share\file.dll',
        'animejanai/bad\x00file.dll',
        'CON',
        'animejanai/CON.txt',
        'animejanai/nul',
        'animejanai/com1.dll',
        'animejanai/LPT9.onnx',
        'prn.txt',
        'aux',
        'animejanai//double.dll',
      ];
      for (final path in unsafe) {
        expect(
          EnhancementDownloadPolicy.isSafeArchiveRelativePath(path),
          isFalse,
          reason: 'Expected unsafe path to be rejected: $path',
        );
      }
    });

    test('ManagedRuntimeIndex JSON round-trip and corrupt payload tolerance', () {
      const index = ManagedRuntimeIndex(
        activeInstallId: 'rel-001',
        releases: <ManagedRuntimeReleaseRecord>[
          ManagedRuntimeReleaseRecord(
            installId: 'rel-001',
            bundleVersion: '3.12.5',
            componentIds: <String>[
              EnhancementComponentIds.overlay,
              EnhancementComponentIds.trtRuntime,
            ],
            componentSha256s: <String, String>{
              EnhancementComponentIds.overlay: 'abc',
            },
            installedAtIso: '2026-12-01T12:00:00Z',
          ),
        ],
        pendingCleanupIds: <String>['rel-000'],
      );

      final restored = ManagedRuntimeIndex.fromJson(
        jsonDecode(jsonEncode(index.toJson())),
      );
      expect(restored.schemaVersion, ManagedRuntimeIndex.currentSchemaVersion);
      expect(restored.activeInstallId, 'rel-001');
      expect(restored.activeRelease, isNotNull);
      expect(restored.activeRelease!.hasBase, isTrue);
      expect(restored.activeRelease!.hasRife, isFalse);
      expect(restored.pendingCleanupIds, <String>['rel-000']);

      expect(ManagedRuntimeIndex.fromJson(null).activeRelease, isNull);
      expect(ManagedRuntimeIndex.fromJson('corrupt').releases, isEmpty);

      final partial = ManagedRuntimeIndex.fromJson(<String, Object?>{
        'schemaVersion': 'bad',
        'activeInstallId': 123,
        'releases': <Object?>[
          'bad-entry',
          <String, Object?>{'installId': ''},
          <String, Object?>{
            'installId': 'rel-002',
            'bundleVersion': '3.12.5',
            'componentIds': <Object?>['animejanai_overlay', 42],
            'componentSha256s': <Object?, Object?>{'a': 1, 'b': 'ok'},
          },
        ],
        'pendingCleanupIds': <Object?>['old-1', 99],
      });
      expect(partial.schemaVersion, ManagedRuntimeIndex.currentSchemaVersion);
      expect(partial.activeInstallId, '');
      expect(partial.releases, hasLength(1));
      expect(partial.releases.single.installId, 'rel-002');
      expect(partial.releases.single.componentIds, <String>[
        'animejanai_overlay',
      ]);
      expect(partial.releases.single.componentSha256s, <String, String>{
        'b': 'ok',
      });
      expect(partial.pendingCleanupIds, <String>['old-1']);
    });

    test('evaluateManagedState covers all 5 ManagedRuntimeStateKind values', () {
      final manifest = EnhancementManifest.official;

      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: ManagedRuntimeIndex.empty,
          manifest: manifest,
          baseFilesVerified: false,
          rifeFileVerified: false,
        ),
        ManagedRuntimeStateKind.notInstalled,
      );

      final baseIndex = ManagedRuntimeIndex(
        activeInstallId: 'rel-base',
        releases: const <ManagedRuntimeReleaseRecord>[
          ManagedRuntimeReleaseRecord(
            installId: 'rel-base',
            bundleVersion: '3.12.5',
            componentIds: <String>[
              EnhancementComponentIds.overlay,
              EnhancementComponentIds.trtRuntime,
            ],
            componentSha256s: <String, String>{},
            installedAtIso: '2026-12-01T00:00:00Z',
          ),
        ],
      );
      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: baseIndex,
          manifest: manifest,
          baseFilesVerified: true,
          rifeFileVerified: false,
        ),
        ManagedRuntimeStateKind.installedBaseOnly,
      );

      final fullIndex = ManagedRuntimeIndex(
        activeInstallId: 'rel-full',
        releases: const <ManagedRuntimeReleaseRecord>[
          ManagedRuntimeReleaseRecord(
            installId: 'rel-full',
            bundleVersion: '3.12.5',
            componentIds: <String>[
              EnhancementComponentIds.overlay,
              EnhancementComponentIds.trtRuntime,
              EnhancementComponentIds.rife,
            ],
            componentSha256s: <String, String>{},
            installedAtIso: '2026-12-01T00:00:00Z',
          ),
        ],
      );
      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: fullIndex,
          manifest: manifest,
          baseFilesVerified: true,
          rifeFileVerified: true,
        ),
        ManagedRuntimeStateKind.installedFull,
      );

      final oldVersionIndex = ManagedRuntimeIndex(
        activeInstallId: 'rel-old',
        releases: const <ManagedRuntimeReleaseRecord>[
          ManagedRuntimeReleaseRecord(
            installId: 'rel-old',
            bundleVersion: '3.12.4',
            componentIds: <String>[
              EnhancementComponentIds.overlay,
              EnhancementComponentIds.trtRuntime,
            ],
            componentSha256s: <String, String>{},
            installedAtIso: '2026-11-01T00:00:00Z',
          ),
        ],
      );
      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: oldVersionIndex,
          manifest: manifest,
          baseFilesVerified: true,
          rifeFileVerified: false,
        ),
        ManagedRuntimeStateKind.updateAvailable,
      );

      // Corrupted when base files fail, rife missing when claimed, or dangling id.
      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: baseIndex,
          manifest: manifest,
          baseFilesVerified: false,
          rifeFileVerified: false,
        ),
        ManagedRuntimeStateKind.corrupted,
      );
      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: fullIndex,
          manifest: manifest,
          baseFilesVerified: true,
          rifeFileVerified: false,
        ),
        ManagedRuntimeStateKind.corrupted,
      );
      expect(
        EnhancementDownloadPolicy.evaluateManagedState(
          index: const ManagedRuntimeIndex(activeInstallId: 'missing-id'),
          manifest: manifest,
          baseFilesVerified: true,
          rifeFileVerified: true,
        ),
        ManagedRuntimeStateKind.corrupted,
      );
    });

    test('ManagedRuntimeSnapshot getters reflect install and update flags', () {
      const baseSnap = ManagedRuntimeSnapshot(
        kind: ManagedRuntimeStateKind.installedBaseOnly,
        activeSource: EnhancementRuntimeSource.managed,
        installedBundleVersion: '3.12.5',
        hasBase: true,
        hasRife: false,
      );
      expect(baseSnap.isInstalled, isTrue);
      expect(baseSnap.canInstallRifeAddon, isTrue);
      expect(baseSnap.hasUpdate, isFalse);

      const fullSnap = ManagedRuntimeSnapshot(
        kind: ManagedRuntimeStateKind.installedFull,
        activeSource: EnhancementRuntimeSource.managed,
        installedBundleVersion: '3.12.5',
        hasBase: true,
        hasRife: true,
      );
      expect(fullSnap.isInstalled, isTrue);
      expect(fullSnap.canInstallRifeAddon, isFalse);
      expect(fullSnap.hasUpdate, isFalse);

      const updateSnap = ManagedRuntimeSnapshot(
        kind: ManagedRuntimeStateKind.updateAvailable,
        activeSource: EnhancementRuntimeSource.managed,
        installedBundleVersion: '3.12.4',
        hasBase: true,
        hasRife: false,
      );
      expect(updateSnap.isInstalled, isTrue);
      expect(updateSnap.hasUpdate, isTrue);
    });

    test('managed defaults split P/B across upgrades and single-model fallback', () {
      const p = EnhancementDownloadPolicy.performanceModelName;
      const b = EnhancementDownloadPolicy.balancedModelName;
      final pb = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();
      final pp = pb.replaceAll(b, p).replaceAll('Balanced', 'Performance');
      final bb = pb.replaceAll(p, b).replaceAll('Performance', 'Balanced');
      const resolve = EnhancementDownloadPolicy.resolveManagedDefaults;
      for (final source in [pp, pb, bb]) {
        expect(resolve(source, performance: true, balanced: true), pb);
        expect(resolve(source, performance: true, balanced: false), pp);
        expect(resolve(source, performance: false, balanced: true), bb);
        expect(resolve(source, performance: false, balanced: false), source);
      }
      final legacy = pp.replaceFirst('frames=no', 'frames=yes').replaceAll('\n', '\r\n');
      expect(
        resolve(legacy, performance: true, balanced: true),
        pb.replaceFirst('frames=no', 'frames=yes').replaceAll('\n', '\r\n'),
      );
      for (final custom in [
        pp.replaceFirst('chain_1_max_fps=31', 'chain_1_max_fps=30'),
        bb.replaceFirst(b, 'user_model'),
        '$pp[slot_4]\nprofile_name=custom\n',
      ]) {
        expect(resolve(custom, performance: true, balanced: true), custom);
      }
    });

    test('defaultManagedAnimeJaNaiConf emits native-first global and 3 verified slots', () {
      final conf = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();
      expect(conf, contains('[global]'));
      expect(conf, contains('config_version=3'));
      expect(conf, contains('backend=TensorRT'));
      expect(conf, contains('native=on'));
      expect(conf, contains('backend_auto_fallback=no'));
      expect(conf, contains('logging=yes'));
      // Mixed RIFE/SPAN profiles must not enable frame-diff reuse by default.
      expect(conf, contains('reuse_held_frames=no'));
      expect(conf, isNot(contains('reuse_held_frames=yes')));

      expect(conf, contains('[slot_1]'));
      expect(conf, contains('profile_name=AnimeJaNai V3.1 Performance + RIFE 4.26'));

      expect(conf, contains('[slot_2]'));
      expect(conf, contains('[slot_2]\nprofile_name=AnimeJaNai V3.1 Balanced\n'));

      expect(conf, contains('[slot_3]'));
      expect(conf, contains('profile_name=RIFE 4.26 Only'));
    });

    test(
      'defaultManagedAnimeJaNaiConf uses upstream 3.12.5 chain syntax '
      '(bare model id, numeric RIFE selector, scene detect/ensemble/before-upscale)',
      () {
        final conf = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();

        // Every upscale chain names the bare model id: the runtime appends the
        // extension, so a `.onnx` suffix makes the chain fail to load.
        expect(
          conf,
          isNot(contains('.onnx')),
          reason: '3.12.5 resolves bare model ids, never file names',
        );
        final slots = conf.split('[slot_');
        expect(slots[1], contains('chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Performance_SPANF3_b5f48_unshuffle_fp16\n'));
        expect(slots[1], contains('chain_1_rife=yes\nchain_1_rife_model=426\n'));
        expect(slots[2], contains('chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16\n'));
        expect(slots[2], contains('chain_1_rife=no\nchain_1_rife_model=\n'));
        expect(slots[3], contains('chain_1_upscale=no\n'));
        expect(slots[3], contains('chain_1_rife=yes\nchain_1_rife_model=426\n'));

        // RIFE selector is the numeric `426`, exactly as upstream ships it.
        expect(
          RegExp(r'^chain_1_rife_model=426$', multiLine: true)
              .allMatches(conf)
              .length,
          2,
          reason: 'S1 and S3 both run RIFE 4.26',
        );
        expect(conf, isNot(contains('rife_v4.26.onnx')));

        // Required 3.12.5 chain keys for all three slots.
        for (final kv in <String>[
          'chain_1_min_resolution=960x540',
          'chain_1_max_resolution=1920x1080',
          'chain_1_min_fps=0',
          'chain_1_max_fps=31',
          'chain_1_rife_factor_numerator=2',
          'chain_1_rife_factor_denominator=1',
          'chain_1_rife_scene_detect_threshold=0.150',
          'chain_1_rife_ensemble=no',
          'chain_1_rife_before_upscale=yes',
        ]) {
          expect(
            RegExp('^${RegExp.escape(kv)}\$', multiLine: true).allMatches(conf).length,
            3,
            reason: '$kv must appear in S1, S2 and S3',
          );
        }

        // Slot-2 is upscale-only: RIFE off and an empty model selector.
        final slot2 = conf.substring(
          conf.indexOf('[slot_2]'),
          conf.indexOf('[slot_3]'),
        );
        expect(slot2, contains('chain_1_upscale=yes'));
        expect(slot2, contains('chain_1_rife=no'));
        expect(slot2, contains('chain_1_rife_model='));
        expect(slot2, isNot(contains('chain_1_rife_model=426')));

        // Slot-3 is interpolation-only: no upscale, no model.
        final slot3 = conf.substring(conf.indexOf('[slot_3]'));
        expect(slot3, contains('chain_1_upscale=no'));
        expect(slot3, contains('chain_1_rife=yes'));
        expect(slot3, isNot(contains('chain_1_model_1_name')));

        // Slot-1 is the flagship: upscale + RIFE.
        final slot1 = conf.substring(
          conf.indexOf('[slot_1]'),
          conf.indexOf('[slot_2]'),
        );
        expect(slot1, contains('chain_1_upscale=yes'));
        expect(slot1, contains('chain_1_rife=yes'));
      },
    );
  });

  group('Managed preflight and session guidance', () {
    const rtx4070 = EnhancementGpuInfo(
      vendorId: 0x10DE,
      name: 'NVIDIA GeForce RTX 4070 SUPER',
      driverVersion: '581.15',
      computeCapabilityMajor: 8,
      computeCapabilityMinor: 9,
    );
    const baseOnlyFiles = EnhancementRuntimeFiles(
      ajiDllPresent: true,
      nvinferPresent: true,
      confPresent: true,
      upscaleModelPresent: true,
      rifeModelDirPresent: false,
      rife426ModelPresent: false,
    );

    test('managed base-only keeps S2 active and blocks S1/S3 fail-open S0 with RIFE add-on hint', () {
      final s2Status = resolveEnhancementStatus(
        const EnhancementSessionInput(
          enabled: true,
          requestedPreset: EnhancementPreset.s2AjiBalanced,
          gpu: rtx4070,
          files: baseOnlyFiles,
          byorBound: true,
          byorVerified: true,
          resolvedSlot: 2,
          rangeStatus: EnhancementRangeStatus.withinRange,
          runtimeSource: EnhancementRuntimeSource.managed,
          runtimeRootDisplay: '托管运行时 3.12.5',
        ),
      );
      expect(s2Status.activation, EnhancementActivation.active);
      expect(s2Status.effectivePreset, EnhancementPreset.s2AjiBalanced);
      expect(s2Status.runtimeSource, EnhancementRuntimeSource.managed);

      for (final preset in <EnhancementPreset>[
        EnhancementPreset.s1UpscaleRife,
        EnhancementPreset.s3RifeOnly,
      ]) {
        final blocked = resolveEnhancementStatus(
          EnhancementSessionInput(
            enabled: true,
            requestedPreset: preset,
            gpu: rtx4070,
            files: baseOnlyFiles,
            byorBound: true,
            byorVerified: true,
            resolvedSlot: preset == EnhancementPreset.s1UpscaleRife ? 1 : 3,
            rangeStatus: EnhancementRangeStatus.withinRange,
            runtimeSource: EnhancementRuntimeSource.managed,
          ),
        );
        expect(blocked.activation, EnhancementActivation.blocked);
        expect(blocked.effectivePreset, EnhancementPreset.s0Passthrough);
        expect(
          blocked.preflight.blockingItems.map((item) => item.id),
          <EnhancementCheckId>[EnhancementCheckId.rifeModelMissing],
        );
        expect(blocked.detail, contains('RIFE 4.26'));
        expect(blocked.detail, contains('控制中心'));
      }
    });

    test('unbound runtime mentions both managed download and BYOR import', () {
      final status = resolveEnhancementStatus(
        const EnhancementSessionInput(
          enabled: true,
          requestedPreset: EnhancementPreset.s2AjiBalanced,
          gpu: rtx4070,
          files: EnhancementRuntimeFiles.none,
          byorBound: false,
          byorVerified: false,
          resolvedSlot: null,
          rangeStatus: EnhancementRangeStatus.unknown,
        ),
      );
      expect(status.activation, EnhancementActivation.notConfigured);
      expect(status.detail, contains('托管运行时'));
      expect(status.detail, contains('导入自备（BYOR）AnimeJaNai 运行时目录'));
    });
  });
}
