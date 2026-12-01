import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('EnhancementManifest official', () {
    test('locks schema/upstream version 3.12.5', () {
      final manifest = EnhancementManifest.official;
      expect(manifest.schemaVersion, 1);
      expect(EnhancementManifest.currentSchemaVersion, 1);
      expect(EnhancementManifest.upstreamVersion, '3.12.5');
      expect(manifest.upstreamVersion, '3.12.5');
    });

    test('contains exactly the three official components', () {
      final manifest = EnhancementManifest.official;
      expect(manifest.components, hasLength(3));
      expect(
        manifest.components.map((component) => component.id).toSet(),
        <String>{
          EnhancementComponentIds.overlay,
          EnhancementComponentIds.trtRuntime,
          EnhancementComponentIds.rife,
        },
      );
    });

    test('uses the exact upstream file names and bundle version', () {
      final manifest = EnhancementManifest.official;
      final overlay = manifest.componentById(EnhancementComponentIds.overlay)!;
      final trt = manifest.componentById(EnhancementComponentIds.trtRuntime)!;
      final rife = manifest.componentById(EnhancementComponentIds.rife)!;

      expect(overlay.fileName, 'mpv-upscale-2x_animejanai-overlay-3.12.5.7z');
      expect(trt.fileName, 'trt-runtime-windows-x64.7z');
      expect(rife.fileName, 'component-rife.7z');
      expect(
        rife.contentsNote,
        'RIFE 4.7–4.26 FP16 ONNX 模型包（含 rife_v4.26.onnx）',
      );
      for (final component in manifest.components) {
        expect(component.bundleVersion, '3.12.5');
      }
    });

    test('verified digests are real 64-hex values with positive bytes', () {
      final manifest = EnhancementManifest.official;
      for (final component in manifest.components) {
        expect(
          component.digestStatus,
          EnhancementDigestStatus.verified,
          reason: component.id,
        );
        expect(component.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(component.sizeBytes, isNotNull);
        expect(component.sizeBytes! > 0, isTrue);
        expect(component.metadataUrl, startsWith('https://github.com/'));
      }
    });

    test('pins upstream release digests verified on 2026-12-01', () {
      final manifest = EnhancementManifest.official;
      expect(
        manifest.componentById(EnhancementComponentIds.overlay)!.sha256,
        '3196a71c3cad1821c26adc4d4f6c474c163e6099a6f3b8762522aba6dcbcbfe8',
      );
      expect(
        manifest.componentById(EnhancementComponentIds.overlay)!.sizeBytes,
        97195077,
      );
      expect(
        manifest.componentById(EnhancementComponentIds.trtRuntime)!.sha256,
        'e90ecfce92ff35af48a595cb16003e4df7a3f77e812737d8e9d14a4a41722d95',
      );
      expect(
        manifest.componentById(EnhancementComponentIds.trtRuntime)!.sizeBytes,
        167328448,
      );
      expect(
        manifest.componentById(EnhancementComponentIds.rife)!.sha256,
        '6605c66e25286528854dbaa71b28b60ff67607d717ec10d4f253c90868e16d72',
      );
      expect(
        manifest.componentById(EnhancementComponentIds.rife)!.sizeBytes,
        462444572,
      );
    });

    test('unverifiable metadata stays explicitly unresolved', () {
      const unresolved = EnhancementComponent(
        id: 'unknown_component',
        fileName: 'unknown.7z',
        bundleVersion: '3.12.5',
        componentVersion: '',
        sizeBytes: null,
        sha256: null,
        digestStatus: EnhancementDigestStatus.unresolved,
        license: 'unresolved',
        metadataUrl: 'https://example.invalid/unknown',
        contentsNote: '未核实',
      );
      final manifest = EnhancementManifest(
        components: <EnhancementComponent>[unresolved],
      );

      expect(manifest.unresolvedComponents, hasLength(1));
      expect(unresolved.isUnresolved, isTrue);
      expect(unresolved.isVerified, isFalse);
      expect(unresolved.sizeBytes, isNull);
      expect(unresolved.sha256, isNull);
      expect(unresolved.license, 'unresolved');
      expect(unresolved.componentVersion, '');
    });

    test('official manifest has no unresolved components', () {
      expect(EnhancementManifest.official.unresolvedComponents, isEmpty);
      expect(
        EnhancementManifest.official.componentById('missing'),
        isNull,
      );
    });

    test('declares reviewable licenses for overlay and leaves NVIDIA/RIFE unresolved',
        () {
      final manifest = EnhancementManifest.official;
      expect(
        manifest.componentById(EnhancementComponentIds.overlay)!.license,
        'GPL-2.0',
      );
      expect(
        manifest.componentById(EnhancementComponentIds.trtRuntime)!.license,
        'unresolved',
      );
      expect(
        manifest.componentById(EnhancementComponentIds.rife)!.license,
        'unresolved',
      );
    });
  });
}