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