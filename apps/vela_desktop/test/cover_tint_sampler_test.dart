import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/cover_tint_sampler.dart';

Future<void> _writeCover(File file) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xFFC54926), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(120, 48);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    await file.writeAsBytes(png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes));
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (name, pixel) in [
    ('black', [0, 0, 0, 255]),
    ('white', [255, 255, 255, 255]),
    ('transparent', [250, 30, 10, 0]),
    ('near gray', [127, 130, 126, 255]),
    ('near black', [20, 0, 0, 255]),
  ]) {
    test('rejects $name pixels', () {
      expect(extractMutedAmbientTintFromRgba(Uint8List.fromList(pixel), 1, 1),
          isNull);
    });
  }

  test('rejects invalid width, height and buffer lengths', () {
    final rgba = Uint8List(4);
    expect(extractMutedAmbientTintFromRgba(rgba, 0, 1), isNull);
    expect(extractMutedAmbientTintFromRgba(rgba, 1, -1), isNull);
    expect(extractMutedAmbientTintFromRgba(rgba, 2, 1), isNull);
    expect(extractMutedAmbientTintFromRgba(rgba, 1 << 40, 1 << 30), isNull);
    expect(extractMutedAmbientTintFromRgba(Uint8List(8), 1, 1), isNull);
  });

  test('extracts a clamped ambient tint from an opaque color mixed with neutral pixels', () {
    final result = extractMutedAmbientTintFromRgba(
      Uint8List.fromList([197, 73, 38, 255, 255, 255, 255, 255]), 2, 1,
    );
    expect(result, isNotNull);
    expect(result, AmbientTintColor.clampAmbientTintArgb(0xFFC54926));
    final argb = ui.Color(result!).toARGB32();
    final red = (argb >> 16) & 0xFF;
    final green = (argb >> 8) & 0xFF;
    final blue = argb & 0xFF;
    expect(argb >> 24, 255);
    expect(red, greaterThan(green));
    expect(green, greaterThan(blue));
  });

  test('boosts dark colorful pixels into perceptible clamped ambient bounds', () {
    final rgba = Uint8List(8 * 8 * 4);
    for (var i = 0; i < rgba.length; i += 4) {
      rgba[i] = 24;
      rgba[i + 1] = 16;
      rgba[i + 2] = 68;
      rgba[i + 3] = 255;
    }
    final result = extractMutedAmbientTintFromRgba(rgba, 8, 8);
    expect(result, isNotNull);
    final argb = result!;
    expect(argb >> 24, 255);
    final b = argb & 0xFF;
    final r = (argb >> 16) & 0xFF;
    final g = (argb >> 8) & 0xFF;
    expect(b, greaterThan(r));
    expect(b, greaterThan(g));
    expect(b, greaterThan(100));
  });

  test('bad bytes and missing or non-file paths fail open', () async {
    final dir = await Directory.systemTemp.createTemp('vela-cover-tint');
    addTearDown(() => dir.delete(recursive: true));
    final bad = await File('${dir.path}/bad.png').writeAsBytes([1, 2, 3]);
    final sampler = CoverTintSampler();
    expect(await sampler.sample(bad), isNull);
    expect(await sampler.sample(File('${dir.path}/missing.png')), isNull);
    expect(await sampler.sample(File(dir.path)), isNull);
  });

  test('valid decode, revision keys and LRU promotion', () async {
    final dir = await Directory.systemTemp.createTemp('vela-cover-lru');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.png');
    final second = File('${dir.path}/second.png');
    final third = File('${dir.path}/third.png');
    for (final file in [first, second, third]) {
      await _writeCover(file);
      await file.setLastModified(DateTime.utc(2026, 1, 1));
    }

    final sampler = CoverTintSampler(capacity: 2);
    final tint = await sampler.sample(first);
    expect(tint, isNotNull);
    expect(await sampler.sample(second), tint);
    for (final file in [first, second]) {
      await file.writeAsBytes([1, 2, 3]);
      await file.setLastModified(DateTime.utc(2026, 1, 1));
    }
    expect(await sampler.sample(first), tint);
    expect(await sampler.sample(third), tint);
    expect(await sampler.sample(first), tint);
    expect(await sampler.sample(second), isNull);
    await first.setLastModified(DateTime.utc(2026, 1, 2));
    expect(await sampler.sample(first), isNull);
  });
}
