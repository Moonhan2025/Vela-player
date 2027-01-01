import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/enhancement_runtime_inspector.dart';

const String _sampleConf = '''
[global]
config_version=3
backend=TensorRT
backend_auto_fallback=yes
native=on
logging=yes
[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16
chain_1_rife=yes
chain_1_rife_model=426
[slot_3]
profile_name=V3.1Sharp1 Balanced
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1Sharp1_Balanced_SPANF3_b8f64_unshuffle_fp16
[slot_5]
profile_name=RIFE 4.26 only
chain_1_rife=yes
chain_1_rife_model=426
''';

const EnhancementGpuInfo _rtx4070 = EnhancementGpuInfo(
  vendorId: 0x10DE,
  name: 'NVIDIA GeForce RTX 4070 SUPER',
  driverVersion: '31.0.15.5222',
);

void main() {
  late Directory tempDir;
  final created = <Directory>[];

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_byor_inspect_');
    created.add(tempDir);
  });

  tearDown(() async {
    for (final dir in created) {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }
    created.clear();
  });

  Future<Directory> createRuntime({
    bool aji = true,
    bool ajiTrt = false,
    bool nvinfer = true,
    bool nvinferUnderInference = false,
    bool nvinferInOfficialPack = false,
    bool conf = true,
    bool onnx = true,
    bool rife426 = true,
    bool statsLog = false,
  }) async {
    final dir = await Directory.systemTemp.createTemp('vela_byor_tree_');
    created.add(dir);
    final animejanai = Directory(p.join(dir.path, 'animejanai'))
      ..createSync(recursive: true);
    final inference = Directory(p.join(animejanai.path, 'inference'))
      ..createSync(recursive: true);

    if (conf) {
      File(p.join(animejanai.path, 'animejanai.conf'))
          .writeAsStringSync(_sampleConf);
    }
    if (aji) {
      File(p.join(inference.path, 'aji.dll')).writeAsBytesSync(<int>[1, 2, 3]);
    }
    if (ajiTrt) {
      File(p.join(inference.path, 'aji_trt.dll'))
          .writeAsBytesSync(<int>[4, 5]);
    }
    if (nvinfer) {
      final Directory location;
      if (nvinferInOfficialPack) {
        location = Directory(
          p.join(
            animejanai.path,
            'runtime',
            'packs',
            'trt-runtime',
            '11.4.0.106-cuda13.4',
          ),
        );
      } else if (nvinferUnderInference) {
        location = Directory(p.join(inference.path, 'cuda'));
      } else {
        location = Directory(p.join(animejanai.path, 'runtime', 'trt'));
      }
      location.createSync(recursive: true);
      File(p.join(location.path, 'nvinfer_11.dll'))
          .writeAsBytesSync(<int>[0]);
    }
    if (onnx) {
      final modelDir = Directory(p.join(animejanai.path, 'onnx'))
        ..createSync(recursive: true);
      File(p.join(modelDir.path, '2x_model.onnx')).writeAsBytesSync(<int>[0]);
    }
    final rifeDir = Directory(p.join(animejanai.path, 'rife'))
      ..createSync(recursive: true);
    if (rife426) {
      File(p.join(rifeDir.path, 'rife_v4.26.onnx'))
          .writeAsBytesSync(<int>[0]);
    }
    if (statsLog) {
      File(p.join(animejanai.path, 'currentanimejanai.log'))
          .writeAsStringSync('log');
    }
    return dir;
  }

  group('enhancement runtime inspector', () {
    test('parses a complete BYOR layout and marks it verified', () async {
      final dir = await createRuntime(statsLog: true);
      final inspection = await inspectEnhancementRuntime(dir.path);

      expect(inspection.error, isNull);
      expect(inspection.confPresent, isTrue);
      expect(inspection.confContent, contains('[slot_1]'));
      expect(inspection.ajiDllPresent, isTrue);
      expect(inspection.nvinferPresent, isTrue);
      expect(inspection.upscaleModelPresent, isTrue);
      expect(inspection.onnxModelCount, 1);
      expect(inspection.rifeModelDirPresent, isTrue);
      expect(inspection.rife426ModelPresent, isTrue);
      expect(inspection.statsLogPresent, isTrue);
      expect(inspection.verified, isTrue);
      expect(inspection.files.ajiDllPresent, isTrue);
      expect(inspection.files.nvinferPresent, isTrue);
      expect(inspection.resolvedAjiDllPath, endsWith('/inference/aji.dll'));
      expect(inspection.resolvedStatsLogPath, endsWith('currentanimejanai.log'));
    });

    test('finds nvinfer_11.dll nested under inference as a fallback', () async {
      final dir = await createRuntime(nvinferUnderInference: true);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.nvinferPresent, isTrue);
      expect(inspection.nvinferPath, isNotNull);
      expect(inspection.nvinferPath, contains('inference'));
    });

    test('finds nvinfer_11.dll in the official runtime pack layout', () async {
      final dir = await createRuntime(nvinferInOfficialPack: true);
      final inspection = await inspectEnhancementRuntime(dir.path);

      expect(inspection.nvinferPresent, isTrue);
      expect(inspection.files.nvinferPresent, isTrue);
      final path = inspection.nvinferPath;
      expect(path, isNotNull);
      expect(path, isNot(contains('\\')));
      expect(
        path,
        endsWith(
          '/animejanai/runtime/packs/trt-runtime/'
          '11.4.0.106-cuda13.4/nvinfer_11.dll',
        ),
      );
    });

    test('missing aji.dll yields ajiDllMissing and lowers verified', () async {
      final dir = await createRuntime(aji: false);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.ajiDllPresent, isFalse);
      expect(inspection.verified, isFalse);

      final preflight = evaluateEnhancementPreflight(
        EnhancementPreflightInput(
          gpu: _rtx4070,
          files: inspection.files,
          preset: EnhancementPreset.s1UpscaleRife,
          byorBound: true,
          byorVerified: inspection.verified,
          presetSlotAvailable: true,
        ),
      );
      expect(
        preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.ajiDllMissing),
      );
    });

    test('missing nvinfer_11.dll yields nvinferMissing', () async {
      final dir = await createRuntime(nvinfer: false);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.nvinferPresent, isFalse);

      final preflight = evaluateEnhancementPreflight(
        EnhancementPreflightInput(
          gpu: _rtx4070,
          files: inspection.files,
          preset: EnhancementPreset.s1UpscaleRife,
          byorBound: true,
          byorVerified: inspection.verified,
          presetSlotAvailable: true,
        ),
      );
      expect(
        preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.nvinferMissing),
      );
    });

    test('missing conf yields confMissing and byorNotVerified warning', () async {
      final dir = await createRuntime(conf: false);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.confPresent, isFalse);
      expect(inspection.verified, isFalse);

      final preflight = evaluateEnhancementPreflight(
        EnhancementPreflightInput(
          gpu: _rtx4070,
          files: inspection.files,
          preset: EnhancementPreset.s1UpscaleRife,
          byorBound: true,
          byorVerified: inspection.verified,
          presetSlotAvailable: true,
        ),
      );
      expect(
        preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.confMissing),
      );
      expect(
        preflight.warnings.map((item) => item.id),
        contains(EnhancementCheckId.byorNotVerified),
      );
    });

    test('missing onnx model yields upscaleModelMissing', () async {
      final dir = await createRuntime(onnx: false);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.upscaleModelPresent, isFalse);

      final preflight = evaluateEnhancementPreflight(
        EnhancementPreflightInput(
          gpu: _rtx4070,
          files: inspection.files,
          preset: EnhancementPreset.s2AjiBalanced,
          byorBound: true,
          byorVerified: inspection.verified,
          presetSlotAvailable: true,
        ),
      );
      expect(
        preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.upscaleModelMissing),
      );
    });

    test('missing rife_v4.26.onnx yields rifeModelMissing', () async {
      final dir = await createRuntime(rife426: false);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.rife426ModelPresent, isFalse);
      expect(inspection.rifeModelDirPresent, isTrue);

      final preflight = evaluateEnhancementPreflight(
        EnhancementPreflightInput(
          gpu: _rtx4070,
          files: inspection.files,
          preset: EnhancementPreset.s3RifeOnly,
          byorBound: true,
          byorVerified: inspection.verified,
          presetSlotAvailable: true,
        ),
      );
      expect(
        preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.rifeModelMissing),
      );
    });

    test('invalid root reports an error and empty files', () async {
      final inspection = await inspectEnhancementRuntime(
        p.join(tempDir.path, 'does-not-exist'),
      );
      expect(inspection.error, isNotNull);
      expect(inspection.verified, isFalse);
      expect(inspection.files.ajiDllPresent, isFalse);
      expect(inspection.files.nvinferPresent, isFalse);

      final preflight = evaluateEnhancementPreflight(
        EnhancementPreflightInput(
          gpu: _rtx4070,
          files: inspection.files,
          preset: EnhancementPreset.s1UpscaleRife,
          byorBound: false,
          byorVerified: inspection.verified,
          presetSlotAvailable: false,
        ),
      );
      expect(
        preflight.blockingItems.map((item) => item.id),
        containsAll(<EnhancementCheckId>[
          EnhancementCheckId.byorNotBound,
          EnhancementCheckId.ajiDllMissing,
        ]),
      );
    });

    test('inspection is strictly read-only', () async {
      final dir = await createRuntime(statsLog: true);
      Map<String, List<int>> snapshot() {
        final map = <String, List<int>>{};
        for (final entity in dir.listSync(recursive: true)) {
          if (entity is File) {
            map[entity.path] = entity.readAsBytesSync();
          } else if (entity is Directory) {
            map[entity.path] = <int>[];
          }
        }
        return map;
      }

      final before = snapshot();
      final first = await inspectEnhancementRuntime(dir.path);
      final second = await inspectEnhancementRuntime(dir.path);
      final after = snapshot();

      expect(after.keys.toSet(), before.keys.toSet());
      for (final entry in before.entries) {
        expect(after[entry.key], entry.value);
      }
      expect(first.files.confPresent, second.files.confPresent);
    });

    test('aji_trt.dll is only a diagnostic hint, never the primary path',
        () async {
      final dir = await createRuntime(aji: false, ajiTrt: true);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.ajiDllPresent, isFalse);
      expect(inspection.ajiTrtDllPresent, isTrue);
      expect(inspection.verified, isFalse);
      expect(
        inspection.warnings.any(
          (warning) => warning.contains('aji_trt.dll'),
        ),
        isTrue,
      );
    });

    test('missing currentanimejanai.log is a warning, not a blocker', () async {
      final dir = await createRuntime(statsLog: false);
      final inspection = await inspectEnhancementRuntime(dir.path);
      expect(inspection.statsLogPresent, isFalse);
      expect(inspection.warnings, isNotEmpty);
      expect(inspection.verified, isTrue);
    });
  });

  group('GPU adapter selection', () {
    GpuAdapterInfo adapter({
      required int vendorId,
      required String description,
      bool active = false,
    }) {
      return GpuAdapterInfo(
        description: description,
        vendorId: vendorId,
        deviceId: 0,
        driverVersion: '31.0.15.5222',
        driverDate: '2025-01-01',
        active: active,
      );
    }

    test('prefers the active NVIDIA adapter over an inactive one', () {
      final selected = selectEnhancementAdapter(<GpuAdapterInfo>[
        adapter(
          vendorId: 0x10DE,
          description: 'NVIDIA GeForce RTX 3060',
        ),
        adapter(
          vendorId: 0x10DE,
          description: 'NVIDIA GeForce RTX 4070 SUPER',
          active: true,
        ),
      ]);
      expect(selected?.description, 'NVIDIA GeForce RTX 4070 SUPER');
      expect(selected?.isNvidia, isTrue);
    });

    test('falls back to a non-NVIDIA active adapter when no NVIDIA exists', () {
      final selected = selectEnhancementAdapter(<GpuAdapterInfo>[
        adapter(vendorId: 0x8086, description: 'Intel UHD 770', active: true),
      ]);
      final gpu = toEnhancementGpuInfo(selected!);
      expect(gpu.isNvidia, isFalse);
      expect(classifyEnhancementGpu(gpu), EnhancementGpuTier.unsupported);
    });

    test('name fallback classifies RTX 40 as official sm89 baseline', () {
      final info = toEnhancementGpuInfo(
        adapter(vendorId: 0x10DE, description: 'NVIDIA GeForce RTX 4060 Laptop'),
      );
      expect(classifyEnhancementGpu(info), EnhancementGpuTier.officialSm89);
    });
  });
}