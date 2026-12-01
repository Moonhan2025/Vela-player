import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const EnhancementGpuInfo _rtx4070 = EnhancementGpuInfo(
  vendorId: 0x10DE,
  name: 'NVIDIA GeForce RTX 4070 SUPER',
  driverVersion: '581.15',
  computeCapabilityMajor: 8,
  computeCapabilityMinor: 9,
);

const EnhancementRuntimeFiles _fullFiles = EnhancementRuntimeFiles(
  ajiDllPresent: true,
  nvinferPresent: true,
  confPresent: true,
  upscaleModelPresent: true,
  rifeModelDirPresent: true,
  rife426ModelPresent: true,
);

EnhancementSessionInput _input({
  bool enabled = true,
  EnhancementPreset preset = EnhancementPreset.s1UpscaleRife,
  EnhancementGpuInfo gpu = _rtx4070,
  EnhancementRuntimeFiles files = _fullFiles,
  bool byorBound = true,
  bool byorVerified = true,
  int? resolvedSlot = 1,
  EnhancementRangeStatus rangeStatus = EnhancementRangeStatus.withinRange,
  String gpuLabel = '',
  String runtimeRootDisplay = '',
  String? lastError,
}) {
  return EnhancementSessionInput(
    enabled: enabled,
    requestedPreset: preset,
    gpu: gpu,
    files: files,
    byorBound: byorBound,
    byorVerified: byorVerified,
    resolvedSlot: resolvedSlot,
    rangeStatus: rangeStatus,
    gpuLabel: gpuLabel,
    runtimeRootDisplay: runtimeRootDisplay,
    lastError: lastError,
  );
}

void main() {
  group('EnhancementRangePolicy', () {
    test('short-side 540 and 1080 are inclusive boundaries', () {
      expect(
        EnhancementRangePolicy.evaluate(width: 960, height: 540, fps: 30),
        EnhancementRangeStatus.withinRange,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 1920, height: 1080, fps: 30),
        EnhancementRangeStatus.withinRange,
      );
    });

    test('539 and 1081 short sides are out of range', () {
      expect(
        EnhancementRangePolicy.evaluate(width: 960, height: 539, fps: 30),
        EnhancementRangeStatus.outOfRange,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 1920, height: 1081, fps: 30),
        EnhancementRangeStatus.outOfRange,
      );
    });

    test('portrait sources use the short side as well', () {
      expect(
        EnhancementRangePolicy.evaluate(width: 540, height: 960, fps: 24),
        EnhancementRangeStatus.withinRange,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 1080, height: 1920, fps: 24),
        EnhancementRangeStatus.withinRange,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 539, height: 960, fps: 24),
        EnhancementRangeStatus.outOfRange,
      );
    });

    test('31 fps is allowed, 31.1 fps is not', () {
      expect(
        EnhancementRangePolicy.evaluate(width: 1920, height: 1080, fps: 31.0),
        EnhancementRangeStatus.withinRange,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 1920, height: 1080, fps: 31.1),
        EnhancementRangeStatus.outOfRange,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 1920, height: 1080, fps: 60),
        EnhancementRangeStatus.outOfRange,
      );
    });

    test('missing or invalid metadata is unknown', () {
      expect(
        EnhancementRangePolicy.evaluate(width: 0, height: 0, fps: 0),
        EnhancementRangeStatus.unknown,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: -1920, height: 1080, fps: 24),
        EnhancementRangeStatus.unknown,
      );
      expect(
        EnhancementRangePolicy.evaluate(
          width: 1920,
          height: 1080,
          fps: double.nan,
        ),
        EnhancementRangeStatus.unknown,
      );
      expect(
        EnhancementRangePolicy.evaluate(width: 1920, height: 1080, fps: 0),
        EnhancementRangeStatus.unknown,
      );
    });
  });

  group('resolveEnhancementStatus', () {
    test('initial status is a safe disabled S0', () {
      final initial = EnhancementStatus.initial;
      expect(initial.enabled, isFalse);
      expect(initial.requestedPreset, EnhancementPreset.s0Passthrough);
      expect(initial.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(initial.activation, EnhancementActivation.disabled);
      expect(initial.gpuTier, EnhancementGpuTier.unsupported);
      expect(initial.resolvedSlot, 0);
      expect(initial.preflight.items, isEmpty);
      expect(initial.isActive, isFalse);
      expect(initial.needsSetup, isFalse);
      expect(initial.headline, '增强已关闭');
    });

    test('disabled wins over a fully configured runtime', () {
      final status = resolveEnhancementStatus(_input(enabled: false));
      expect(status.activation, EnhancementActivation.disabled);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.isActive, isFalse);
    });

    test('requested S0 is ready even without GPU/runtime/slot', () {
      final status = resolveEnhancementStatus(
        _input(
          preset: EnhancementPreset.s0Passthrough,
          gpu: const EnhancementGpuInfo(
            vendorId: 0x1002,
            name: 'AMD Radeon',
            driverVersion: '',
          ),
          files: EnhancementRuntimeFiles.none,
          byorBound: false,
          byorVerified: false,
          resolvedSlot: null,
        ),
      );
      expect(status.activation, EnhancementActivation.ready);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.preflight.ready, isTrue);
      expect(status.headline, '原画直通');
    });

    test('unbound BYOR becomes notConfigured with setup guidance', () {
      final status = resolveEnhancementStatus(
        _input(byorBound: false, files: EnhancementRuntimeFiles.none),
      );
      expect(status.activation, EnhancementActivation.notConfigured);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.needsSetup, isTrue);
      expect(
        status.preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.byorNotBound),
      );
      expect(status.detail, contains('导入自备（BYOR）AnimeJaNai 运行时目录'));
    });

    test('preflight blocking becomes blocked and falls back to S0', () {
      final status = resolveEnhancementStatus(
        _input(files: EnhancementRuntimeFiles.none),
      );
      expect(status.activation, EnhancementActivation.blocked);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.preflight.ready, isFalse);
      expect(status.needsSetup, isTrue);
    });

    test('out-of-range source bypasses with the exact user-facing message', () {
      final status = resolveEnhancementStatus(
        _input(
          preset: EnhancementPreset.s2AjiBalanced,
          resolvedSlot: 3,
          rangeStatus: EnhancementRangeStatus.outOfRange,
        ),
      );
      expect(status.activation, EnhancementActivation.bypassed);
      expect(status.isBypassed, isTrue);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.bypassReason, EnhancementBypassReason.sourceOutOfRange);
      expect(
        status.headline,
        EnhancementStatus.sourceOutOfRangeMessage,
      );
      expect(status.detail, '当前片源超出增强范围，已自动原画直通');
    });

    test('unknown range never bypasses early', () {
      final status = resolveEnhancementStatus(
        _input(rangeStatus: EnhancementRangeStatus.unknown),
      );
      expect(status.activation, EnhancementActivation.active);
      expect(status.isBypassed, isFalse);
    });

    test('missing resolved slot blocks even when the rest is ready', () {
      final status = resolveEnhancementStatus(_input(resolvedSlot: null));
      expect(status.activation, EnhancementActivation.blocked);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(
        status.preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.presetSlotMissing),
      );
    });

    test('fully satisfied S1 becomes active', () {
      final status = resolveEnhancementStatus(
        _input(
          gpuLabel: 'RTX 4070 SUPER',
          runtimeRootDisplay: 'BYOR 运行时',
        ),
      );
      expect(status.activation, EnhancementActivation.active);
      expect(status.isActive, isTrue);
      expect(status.effectivePreset, EnhancementPreset.s1UpscaleRife);
      expect(status.bypassReason, isNull);
      expect(status.detail, contains('RTX 4070 SUPER'));
      expect(status.detail, contains('BYOR 运行时'));
      expect(status.headline, contains('S1'));
    });

    test('unverified BYOR warns but still activates', () {
      final status = resolveEnhancementStatus(_input(byorVerified: false));
      expect(status.activation, EnhancementActivation.active);
      expect(status.preflight.ready, isTrue);
      expect(
        status.preflight.warnings.map((item) => item.id),
        contains(EnhancementCheckId.byorNotVerified),
      );
    });

    test('lastError fails open to blocked/S0', () {
      final status = resolveEnhancementStatus(_input(lastError: 'conf 解析失败'));
      expect(status.activation, EnhancementActivation.blocked);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.lastError, 'conf 解析失败');
      expect(status.detail, 'conf 解析失败');
    });

    test('lastError does not override disabled or S0', () {
      final disabled = resolveEnhancementStatus(
        _input(enabled: false, lastError: 'boom'),
      );
      expect(disabled.activation, EnhancementActivation.disabled);

      final s0 = resolveEnhancementStatus(
        _input(
          preset: EnhancementPreset.s0Passthrough,
          lastError: 'boom',
        ),
      );
      expect(s0.activation, EnhancementActivation.ready);
    });

    test('unsupported GPU with S1 is blocked', () {
      final status = resolveEnhancementStatus(
        _input(
          gpu: const EnhancementGpuInfo(
            vendorId: 0x8086,
            name: 'Intel UHD Graphics 770',
            driverVersion: '31.0.101',
          ),
        ),
      );
      expect(status.activation, EnhancementActivation.blocked);
      expect(status.gpuTier, EnhancementGpuTier.unsupported);
    });
  });
}