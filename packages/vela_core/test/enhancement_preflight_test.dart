import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const EnhancementGpuInfo _rtx4070 = EnhancementGpuInfo(
  vendorId: 0x10DE,
  name: 'NVIDIA GeForce RTX 4070 SUPER',
  driverVersion: '581.15',
  computeCapabilityMajor: 8,
  computeCapabilityMinor: 9,
);

const EnhancementGpuInfo _rtx3080 = EnhancementGpuInfo(
  vendorId: 0x10DE,
  name: 'NVIDIA GeForce RTX 3080',
  driverVersion: '581.15',
  computeCapabilityMajor: 8,
  computeCapabilityMinor: 6,
);

const EnhancementGpuInfo _rtx2060 = EnhancementGpuInfo(
  vendorId: 0x10DE,
  name: 'NVIDIA GeForce RTX 2060',
  driverVersion: '581.15',
  computeCapabilityMajor: 7,
  computeCapabilityMinor: 5,
);

const EnhancementRuntimeFiles _fullFiles = EnhancementRuntimeFiles(
  ajiDllPresent: true,
  nvinferPresent: true,
  confPresent: true,
  upscaleModelPresent: true,
  rifeModelDirPresent: true,
  rife426ModelPresent: true,
);

EnhancementPreflightResult _preflight({
  EnhancementPreset preset = EnhancementPreset.s1UpscaleRife,
  EnhancementGpuInfo gpu = _rtx4070,
  EnhancementRuntimeFiles files = _fullFiles,
  bool byorBound = true,
  bool byorVerified = true,
  bool presetSlotAvailable = true,
}) {
  return evaluateEnhancementPreflight(
    EnhancementPreflightInput(
      gpu: gpu,
      files: files,
      preset: preset,
      byorBound: byorBound,
      byorVerified: byorVerified,
      presetSlotAvailable: presetSlotAvailable,
    ),
  );
}

Set<EnhancementCheckId> _ids(EnhancementPreflightResult result) =>
    result.items.map((item) => item.id).toSet();

void main() {
  group('classifyEnhancementGpu', () {
    test('RTX 40 sm89 is the official baseline', () {
      expect(
        classifyEnhancementGpu(_rtx4070),
        EnhancementGpuTier.officialSm89,
      );
    });

    test('RTX 30 sm75–sm86 is try-run', () {
      expect(
        classifyEnhancementGpu(_rtx3080),
        EnhancementGpuTier.tryRunSm75To86,
      );
      expect(
        classifyEnhancementGpu(_rtx2060),
        EnhancementGpuTier.tryRunSm75To86,
      );
    });

    test('name fallback classifies RTX 40 / 30 / 20 without capability', () {
      const rtx4090 = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA GeForce RTX 4090',
        driverVersion: '581.15',
      );
      const rtx3060 = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA GeForce RTX 3060 Laptop GPU',
        driverVersion: '581.15',
      );
      const rtx2080 = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA GeForce RTX 2080 Ti',
        driverVersion: '581.15',
      );
      expect(
        classifyEnhancementGpu(rtx4090),
        EnhancementGpuTier.officialSm89,
      );
      expect(
        classifyEnhancementGpu(rtx3060),
        EnhancementGpuTier.tryRunSm75To86,
      );
      expect(
        classifyEnhancementGpu(rtx2080),
        EnhancementGpuTier.tryRunSm75To86,
      );
    });

    test('unknown NVIDIA name without capability is unsupported', () {
      const unknown = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA Graphics Device',
        driverVersion: '581.15',
      );
      expect(
        classifyEnhancementGpu(unknown),
        EnhancementGpuTier.unsupported,
      );
    });

    test('sm90 and other capabilities are unsupported', () {
      const sm90 = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA H100',
        driverVersion: '581.15',
        computeCapabilityMajor: 9,
        computeCapabilityMinor: 0,
      );
      const sm70 = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA Tesla V100',
        driverVersion: '581.15',
        computeCapabilityMajor: 7,
        computeCapabilityMinor: 0,
      );
      expect(classifyEnhancementGpu(sm90), EnhancementGpuTier.unsupported);
      expect(classifyEnhancementGpu(sm70), EnhancementGpuTier.unsupported);
    });

    test('non-NVIDIA vendors are unsupported even with NVIDIA-like capability',
        () {
      const intel = EnhancementGpuInfo(
        vendorId: 0x8086,
        name: 'Intel Arc A770',
        driverVersion: '31.0.101',
        computeCapabilityMajor: 8,
        computeCapabilityMinor: 9,
      );
      const amd = EnhancementGpuInfo(
        vendorId: 0x1002,
        name: 'AMD Radeon RX 7900 XTX',
        driverVersion: '24.10.1',
      );
      expect(classifyEnhancementGpu(intel), EnhancementGpuTier.unsupported);
      expect(classifyEnhancementGpu(amd), EnhancementGpuTier.unsupported);
    });

    test('driver version does not change the hardware tier', () {
      const noDriver = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA GeForce RTX 4070',
        driverVersion: '',
      );
      expect(
        classifyEnhancementGpu(noDriver),
        EnhancementGpuTier.officialSm89,
      );
      expect(noDriver.hasDriverVersion, isFalse);
    });
  });

  group('evaluateEnhancementPreflight', () {
    test('S0 is always ready even with nothing installed', () {
      final result = _preflight(
        preset: EnhancementPreset.s0Passthrough,
        gpu: const EnhancementGpuInfo(
          vendorId: 0x1002,
          name: 'AMD Radeon',
          driverVersion: '',
        ),
        files: EnhancementRuntimeFiles.none,
        byorBound: false,
        byorVerified: false,
        presetSlotAvailable: false,
      );
      expect(result.ready, isTrue);
      expect(result.items, isEmpty);
      expect(result.blockingItems, isEmpty);
      expect(result.summary, '增强运行时就绪');
    });

    test('S1 with the full runtime is ready', () {
      final result = _preflight();
      expect(result.gpuTier, EnhancementGpuTier.officialSm89);
      expect(result.ready, isTrue);
      expect(result.items, isEmpty);
    });

    test('S1 with all files missing reports the five file checks as blocking',
        () {
      final result = _preflight(files: EnhancementRuntimeFiles.none);
      expect(result.ready, isFalse);
      expect(
        _ids(result),
        <EnhancementCheckId>{
          EnhancementCheckId.ajiDllMissing,
          EnhancementCheckId.nvinferMissing,
          EnhancementCheckId.confMissing,
          EnhancementCheckId.upscaleModelMissing,
          EnhancementCheckId.rifeModelMissing,
        },
      );
      expect(result.blockingItems, hasLength(5));
      expect(result.summary, '缺少 5 项增强条件');
    });

    test('S2 does not require the RIFE 4.26 model', () {
      const noRife = EnhancementRuntimeFiles(
        ajiDllPresent: true,
        nvinferPresent: true,
        confPresent: true,
        upscaleModelPresent: true,
        rifeModelDirPresent: false,
        rife426ModelPresent: false,
      );
      final result = _preflight(
        preset: EnhancementPreset.s2AjiBalanced,
        files: noRife,
      );
      expect(result.ready, isTrue);
    });

    test('S2 still requires aji/nvinfer/conf/upscale model', () {
      const onlyRife = EnhancementRuntimeFiles(
        ajiDllPresent: false,
        nvinferPresent: false,
        confPresent: false,
        upscaleModelPresent: false,
        rifeModelDirPresent: true,
        rife426ModelPresent: true,
      );
      final result = _preflight(
        preset: EnhancementPreset.s2AjiBalanced,
        files: onlyRife,
      );
      expect(
        _ids(result),
        <EnhancementCheckId>{
          EnhancementCheckId.ajiDllMissing,
          EnhancementCheckId.nvinferMissing,
          EnhancementCheckId.confMissing,
          EnhancementCheckId.upscaleModelMissing,
        },
      );
    });

    test('S3 requires RIFE 4.26 but not the upscale model', () {
      const rifeOnly = EnhancementRuntimeFiles(
        ajiDllPresent: true,
        nvinferPresent: true,
        confPresent: true,
        upscaleModelPresent: false,
        rifeModelDirPresent: true,
        rife426ModelPresent: true,
      );
      final ok = _preflight(
        preset: EnhancementPreset.s3RifeOnly,
        files: rifeOnly,
      );
      expect(ok.ready, isTrue);

      const noRife = EnhancementRuntimeFiles(
        ajiDllPresent: true,
        nvinferPresent: true,
        confPresent: true,
        upscaleModelPresent: true,
        rifeModelDirPresent: true,
        rife426ModelPresent: false,
      );
      final missing = _preflight(
        preset: EnhancementPreset.s3RifeOnly,
        files: noRife,
      );
      expect(missing.ready, isFalse);
      expect(_ids(missing), <EnhancementCheckId>{
        EnhancementCheckId.rifeModelMissing,
      });
    });

    test('unbound BYOR is blocking on enhancement presets', () {
      final result = _preflight(byorBound: false);
      expect(result.ready, isFalse);
      expect(_ids(result), contains(EnhancementCheckId.byorNotBound));
    });

    test('unverified BYOR is a warning, not blocking', () {
      final result = _preflight(byorVerified: false);
      expect(result.ready, isTrue);
      expect(result.blockingItems, isEmpty);
      expect(result.warnings, hasLength(1));
      expect(result.warnings.single.id, EnhancementCheckId.byorNotVerified);
      expect(result.summary, '可试运行（存在提示）');
    });

    test('missing driver is blocking', () {
      const noDriver = EnhancementGpuInfo(
        vendorId: 0x10DE,
        name: 'NVIDIA GeForce RTX 4070',
        driverVersion: '  ',
        computeCapabilityMajor: 8,
        computeCapabilityMinor: 9,
      );
      final result = _preflight(gpu: noDriver);
      expect(result.ready, isFalse);
      expect(_ids(result), <EnhancementCheckId>{
        EnhancementCheckId.driverMissing,
      });
    });

    test('try-run tier is a warning and keeps the preset usable', () {
      final result = _preflight(gpu: _rtx3080);
      expect(result.ready, isTrue);
      expect(result.warnings.single.id, EnhancementCheckId.gpuTryRun);
      expect(result.gpuTier, EnhancementGpuTier.tryRunSm75To86);
    });

    test('unsupported GPU is blocking', () {
      const amd = EnhancementGpuInfo(
        vendorId: 0x1002,
        name: 'AMD Radeon RX 7900 XTX',
        driverVersion: '24.10.1',
      );
      final result = _preflight(gpu: amd);
      expect(result.ready, isFalse);
      expect(result.gpuTier, EnhancementGpuTier.unsupported);
      expect(_ids(result), contains(EnhancementCheckId.gpuUnsupported));
    });

    test('missing preset slot is blocking', () {
      final result = _preflight(presetSlotAvailable: false);
      expect(result.ready, isFalse);
      expect(_ids(result), <EnhancementCheckId>{
        EnhancementCheckId.presetSlotMissing,
      });
    });

    test('stacked problems preserve blocking/warning separation', () {
      final result = _preflight(
        gpu: _rtx2060,
        files: EnhancementRuntimeFiles.none,
        byorBound: false,
        byorVerified: false,
        presetSlotAvailable: false,
      );
      expect(result.ready, isFalse);
      expect(result.warnings.map((item) => item.id), <EnhancementCheckId>[
        EnhancementCheckId.gpuTryRun,
        EnhancementCheckId.byorNotVerified,
      ]);
      expect(result.blockingItems.length, greaterThan(5));
    });
  });
}