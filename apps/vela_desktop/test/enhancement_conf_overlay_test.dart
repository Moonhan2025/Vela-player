import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/enhancement_conf_overlay.dart';

const String _sourceConf = '''
# BYOR runtime profile (read-only source)
[global]
config_version=3
backend=DirectML
backend_auto_fallback=yes
native=off
logging=yes
# keep this comment
[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_upscale=yes
chain_1_rife=yes
''';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_conf_overlay_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('EnhancementConfOverlay', () {
    const balanced = '2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16';
    const performance = '2x_AnimeJaNai_HD_V3.1_Performance_SPANF3_b5f48_unshuffle_fp16';
    final current = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();
    final old = current
        .replaceAll('V3.1 Performance', 'V3.1 Balanced')
        .replaceAll(performance, balanced)
        .replaceFirst('reuse_held_frames=no', 'reuse_held_frames=yes');

    final bothP = current
        .replaceAll('V3.1 Balanced', 'V3.1 Performance')
        .replaceAll(balanced, performance);
    final split = old.replaceFirst(balanced, performance)
        .replaceFirst('V3.1 Balanced', 'V3.1 Performance')
        .replaceFirst('reuse_held_frames=yes', 'reuse_held_frames=no');

    test('managed B/B, P/P and P/B default to P/B without rewriting the source', () async {
      final file = File(p.join(tempDir.path, 'source.conf'));
      final overlay = p.join(tempDir.path, 'overlay.conf');
      await File(p.join(tempDir.path, '$performance.onnx')).writeAsBytes([1]);
      await File(p.join(tempDir.path, '$balanced.onnx')).writeAsBytes([1]);
      for (final content in [
        old,
        bothP,
        split.replaceAll('\n', '\r\n'),
      ]) {
        await file.writeAsString(content);
        for (var i = 0; i < 2; i++) {
          final result = await EnhancementConfOverlay.build(
            sourceConfPath: file.path,
            overlayPath: overlay,
            managedModelDir: tempDir.path,
          );
          expect(result.content.trim(), split.trim());
          expect(await file.readAsString(), content);
        }
      }
    });

    test('missing P, empty P, BYOR and custom profiles keep their chains', () async {
      Future<void> check(String source, String? dir) async {
        final result = await EnhancementConfOverlay.build(
          sourceConfPath: 'source.conf',
          sourceContent: source,
          managedModelDir: dir,
          overlayPath: 'overlay.conf',
          persistToDisk: false,
        );
        expect(balanced.allMatches(result.content).length, 2);
      }
      final model = File(p.join(tempDir.path, '$performance.onnx'));
      await check(old, tempDir.path);
      await model.create();
      await check(old, tempDir.path);
      await model.writeAsBytes([1]);
      await check(old, null);
      await check(old.replaceFirst('max_fps=31', 'max_fps=30'), tempDir.path);
    });

    test('managed defaults use the single available model and split after repair', () async {
      for (final (hasP, hasB, first, second) in [
        (false, true, balanced, balanced),
        (true, false, performance, performance),
        (true, true, performance, balanced),
      ]) {
        await File(p.join(tempDir.path, '$performance.onnx')).writeAsBytes(hasP ? [1] : []);
        await File(p.join(tempDir.path, '$balanced.onnx')).writeAsBytes(hasB ? [1] : []);
        final result = await EnhancementConfOverlay.build(
          sourceConfPath: 'source.conf',
          sourceContent: current,
          managedModelDir: tempDir.path,
          overlayPath: 'overlay.conf',
          persistToDisk: false,
        );
        expect(result.content, stringContainsInOrder([
          '[slot_1]', first, 'chain_1_rife_model=426',
          '[slot_2]', second, 'chain_1_rife=no',
          '[slot_3]', 'chain_1_upscale=no', 'chain_1_rife_model=426',
        ]));
      }
    });

    test('pinned decisions override non-empty but rejected models', () async {
      for (final name in [performance, balanced]) {
        await File(p.join(tempDir.path, '$name.onnx')).writeAsBytes([1]);
      }
      for (final (hasP, hasB, first, second) in [
        (true, true, performance, balanced),
        (true, false, performance, performance),
        (false, true, balanced, balanced),
      ]) {
        final result = await EnhancementConfOverlay.build(
          sourceConfPath: 'source.conf',
          sourceContent: bothP,
          managedModelDir: tempDir.path,
          verifiedManagedPerformance: hasP,
          verifiedManagedBalanced: hasB,
          overlayPath: 'overlay.conf',
          persistToDisk: false,
        );
        expect(result.content, stringContainsInOrder([
          '[slot_1]', first, '[slot_2]', second, '[slot_3]',
        ]));
      }
    });

    test('an explicit S2 binding keeps B while unbound S1 gets P', () async {
      await File(p.join(tempDir.path, '$performance.onnx')).writeAsBytes([1]);
      const slot = EnhancementConfigurableSlot.upscale;
      final result = await EnhancementConfOverlay.build(
        sourceConfPath: 'source.conf',
        sourceContent: old,
        managedModelDir: tempDir.path,
        overlayPath: 'overlay.conf',
        persistToDisk: false,
        bindings: const {
          slot: EnhancementChainOption(
            id: 'managed:s2:chain_1',
            sourceSlot: 2,
            chainKey: 'chain_1',
            label: 'My Balanced',
            slotCategory: slot,
            origin: EnhancementChainOrigin.managed,
            usesRife: false,
          ),
        },
        targets: const {slot: 2},
      );
      expect(result.content, contains('profile_name=My Balanced'));
      expect(result.content, stringContainsInOrder([performance, '[slot_2]', balanced]));
    });

    test('mixed RIFE and upscale slots default to no held frame reuse', () async {
      const source = '[global]\nreuse_held_frames=yes\nREUSE_HELD_FRAMES=YES\n'
          '[slot_8]\nchain_4_rife=yes\n[slot_12]\nchain_3_upscale=yes\n';
      for (final choice in [null, true, false]) {
        final output = await EnhancementConfOverlay.build(
          sourceConfPath: 'source.conf',
          sourceContent: source,
          overlayPath: 'overlay.conf',
          persistToDisk: false,
          globalEngineOverrides: GlobalEngineOverrides(
            reuseHeldFrames: choice, logging: true,
          ),
        );
        final expected = choice == true ? 'yes' : 'no';
        expect('reuse_held_frames=$expected'.allMatches(output.content), hasLength(2));
        expect(output.content, contains('logging=yes'));
      }
    });

    test('mixed multi-chain profiles disable reuse unless explicitly enabled', () {
      for (final extra in ['', '[slot_2]\nchain_1_upscale=yes\n']) {
        final source = '[global]\nreuse_held_frames=yes\n'
            '[slot_1]\nchain_1_rife=yes\nchain_2_upscale=yes\n$extra';
        expect(EnhancementConfOverlay.applyNativeFirst(source),
            contains('reuse_held_frames=no'));
        expect(EnhancementConfOverlay.applyNativeFirst(
          source,
          globalEngineOverrides: const GlobalEngineOverrides(reuseHeldFrames: true),
        ), contains('reuse_held_frames=yes'));
      }
    });

    test('mixed detection includes workshop chains after slot allocation', () async {
      for (final choice in [null, true, false]) {
        final result = await EnhancementConfOverlay.build(
          sourceConfPath: 'source.conf',
          sourceContent: '[global]\nreuse_held_frames=yes\n'
              '[slot_1]\nchain_1_upscale=yes\nchain_7_upscale=yes\n',
          overlayPath: 'overlay.conf',
          customSlots: const [
            CustomEnhancementSlot(
              id: 'ai',
              name: 'RIFE',
              chains: [CustomEnhancementChain(rife: true)],
            ),
          ],
          globalEngineOverrides: GlobalEngineOverrides(reuseHeldFrames: choice),
          persistToDisk: false,
        );
        expect(result.customSlotPhysicalIndices['ai'], 2);
        expect(result.content, contains(choice == true
            ? 'reuse_held_frames=yes' : 'reuse_held_frames=no'));
      }
    });

    test('profiles without a pure upscale chain preserve the source choice', () {
      for (final extra in [
        '',
        '[slot_2]\nchain_1_rife=yes\n',
        '[slot_2]\n# vela-custom-slot=user\nchain_1_rife=yes\n',
      ]) {
        final source = '[global]\nreuse_held_frames=yes\n'
            '[slot_1]\nchain_1_rife=yes\nchain_1_upscale=yes\n$extra';
        expect(EnhancementConfOverlay.applyNativeFirst(source),
            contains('reuse_held_frames=yes'));
      }
    });

    test('overrides exactly the three native-first fields', () {
      final overlay = EnhancementConfOverlay.applyNativeFirst(_sourceConf);

      expect(overlay, contains('backend=TensorRT'));
      expect(overlay, contains('native=on'));
      expect(overlay, contains('backend_auto_fallback=no'));
      expect(overlay, isNot(contains('backend=DirectML')));
      expect(overlay, isNot(contains('native=off')));
      expect(overlay, isNot(contains('backend_auto_fallback=yes')));
      expect(EnhancementNativeFirst.backend, 'TensorRT');
      expect(EnhancementNativeFirst.native, 'on');
      expect(EnhancementNativeFirst.backendAutoFallback, 'no');
    });

    test('preserves comments, ordering and all other lines verbatim', () {
      final overlay = EnhancementConfOverlay.applyNativeFirst(_sourceConf);

      expect(overlay, contains('# BYOR runtime profile (read-only source)'));
      expect(overlay, contains('# keep this comment'));
      expect(overlay, contains('config_version=3'));
      expect(overlay, contains('logging=yes'));
      expect(overlay, contains('[slot_1]'));
      expect(overlay, contains('profile_name=HD Upscale + RIFE 2x'));
      expect(overlay, contains('chain_1_rife=yes'));
      // Section order is untouched: global keys still precede [slot_1].
      expect(
        overlay.indexOf('config_version=3'),
        lessThan(overlay.indexOf('[slot_1]')),
      );
    });

    test('does not touch a source that is already native-first', () {
      const already = '''
[global]
backend=TensorRT
native=on
backend_auto_fallback=no
[slot_1]
chain_1_upscale=yes
''';
      final overlay = EnhancementConfOverlay.applyNativeFirst(already);
      expect(overlay, contains('backend=TensorRT'));
      expect(overlay, contains('native=on'));
      expect(overlay, contains('backend_auto_fallback=no'));
      expect('backend=TensorRT'.allMatches(overlay), hasLength(1));
    });

    test('creates a [global] section when the source has none', () {
      const noGlobal = '''
[slot_1]
profile_name=RIFE only
chain_1_rife=yes
''';
      final overlay = EnhancementConfOverlay.applyNativeFirst(noGlobal);
      expect(overlay.startsWith('[global]\n'), isTrue);
      expect(overlay, contains('backend=TensorRT'));
      expect(overlay, contains('native=on'));
      expect(overlay, contains('backend_auto_fallback=no'));
      expect(overlay, contains('[slot_1]'));
      expect(
        overlay.indexOf('backend_auto_fallback=no'),
        lessThan(overlay.indexOf('[slot_1]')),
      );
    });

    test('inserts missing keys into an existing [global]', () {
      const partial = '''
[global]
config_version=3
native=on
[slot_1]
chain_1_rife=yes
[slot_2]
chain_1_upscale=yes
''';
      final overlay = EnhancementConfOverlay.applyNativeFirst(partial);
      final globalStart = overlay.indexOf('[global]');
      final slotStart = overlay.indexOf('[slot_1]');
      final block = overlay.substring(globalStart, slotStart);
      expect(block, contains('native=on'));
      expect(block, contains('backend=TensorRT'));
      expect(block, contains('backend_auto_fallback=no'));
      expect(overlay.indexOf('backend=TensorRT'), lessThan(slotStart));
    });

    test('rewrites duplicate global keys so auto fallback cannot survive', () {
      const duplicated = '''
[global]
backend=DirectML
config_version=3
backend_auto_fallback=yes
native=off
backend_auto_fallback=yes
[slot_1]
chain_1_rife=yes
''';
      final overlay = EnhancementConfOverlay.applyNativeFirst(duplicated);
      expect('backend_auto_fallback=yes'.allMatches(overlay), isEmpty);
      expect('backend_auto_fallback=no'.allMatches(overlay), hasLength(2));
    });

    test('build writes the overlay atomically and keeps source bytes intact',
        () async {
      final source = File(p.join(tempDir.path, 'animejanai.conf'))
        ..writeAsStringSync(_sourceConf);
      final sourceBytes = source.readAsBytesSync();
      final overlayPath = p.join(tempDir.path, 'data', 'vela_enhancement.conf');

      final result = await EnhancementConfOverlay.build(
        sourceConfPath: source.path,
        overlayPath: overlayPath,
      );

      expect(result.written, isTrue);
      expect(result.overlayPath, overlayPath);
      expect(File(overlayPath).existsSync(), isTrue);
      expect(File('$overlayPath.tmp').existsSync(), isFalse);

      final written = File(overlayPath).readAsStringSync();
      expect(written, result.content);
      expect(written, contains('backend=TensorRT'));
      expect(written, contains('native=on'));
      expect(written, contains('backend_auto_fallback=no'));

      // The BYOR source is strictly read-only.
      expect(source.readAsBytesSync(), sourceBytes);
    });

    test('build with persistToDisk=false only returns the content', () async {
      final source = File(p.join(tempDir.path, 'animejanai.conf'))
        ..writeAsStringSync(_sourceConf);
      final overlayPath = p.join(tempDir.path, 'vela_enhancement.conf');

      final result = await EnhancementConfOverlay.build(
        sourceConfPath: source.path,
        overlayPath: overlayPath,
        persistToDisk: false,
      );

      expect(result.written, isFalse);
      expect(result.content, contains('backend=TensorRT'));
      expect(File(overlayPath).existsSync(), isFalse);
      expect(File('$overlayPath.tmp').existsSync(), isFalse);
    });
  });
}
