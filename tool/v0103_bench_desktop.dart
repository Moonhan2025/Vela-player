import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/media/cover_tint_sampler.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';

/// Reproducible desktop performance benchmark covering `DanmakuLayoutEngine`
/// (simulated 160Hz dense playback) and cover tint/cache paths.
///
/// Usage (from `apps/vela_desktop`):
///   flutter test ../../tool/v0103_bench_desktop.dart
void main() {
  test('Vela v0.10.3 Desktop Benchmarks', () async {
    final lines = <String>['=== Vela v0.10.3 Desktop Benchmarks ==='];

    lines.add(_benchDanmakuLayoutEngine());
    lines.add(_benchCoverTintExtraction());
    lines.add(await _benchThumbCacheHitAndMiss());

    for (final line in lines) {
      // ignore: avoid_print
      print(line);
    }
  });
}

String _benchDanmakuLayoutEngine() {
  final comments = <DanmakuComment>[
    for (var i = 0; i < 4000; i++)
      DanmakuComment(
        id: 'd_$i',
        sourceId: 'src_${i % 2}',
        timestamp: Duration(milliseconds: i * 15), // ~66 comments/sec over 60s
        text: i % 4 == 0
            ? '高能弹幕测试文本 #$i'
            : '名场面打卡 ${i % 100}',
        mode: switch (i % 12) {
          0 => DanmakuMode.topFixed,
          11 => DanmakuMode.bottomFixed,
          _ => DanmakuMode.scrollRtl,
        },
        colorArgb: 0xFFFFFFFF,
        isSelf: i % 300 == 0,
      ),
  ];
  final mergeCounts = <String, int>{
    for (var i = 0; i < 4000; i += 5) 'd_$i': (i % 7) + 2,
  };

  double measureWidth(String text, double fontSize) =>
      text.length * fontSize * 0.65;

  // Warmup
  final warmupEngine = DanmakuLayoutEngine(
    comments: comments,
    canvasWidth: 1920,
    canvasHeight: 1080,
    measureWidth: measureWidth,
    mergeCountFor: (id) => mergeCounts[id] ?? 1,
    maxVisibleLanes: 14,
    maxScreenDanmaku: 40,
  );
  var activeSum = 0;
  for (var f = 0; f < 300; f++) {
    activeSum += warmupEngine
        .advance(Duration(microseconds: f * 6250))
        .length;
  }

  // Simulated 160Hz (6.25ms step) across 60 seconds = 9,600 frames.
  const frames = 9600;
  const frameStepUs = 6250;
  final engine = DanmakuLayoutEngine(
    comments: comments,
    canvasWidth: 1920,
    canvasHeight: 1080,
    measureWidth: measureWidth,
    mergeCountFor: (id) => mergeCounts[id] ?? 1,
    maxVisibleLanes: 14,
    maxScreenDanmaku: 40,
  );

  final sw = Stopwatch()..start();
  for (var f = 0; f < frames; f++) {
    final pos = Duration(microseconds: f * frameStepUs);
    activeSum += engine.advance(pos).length;
    if (f % 160 == 0) {
      // Simulate periodic upcoming prewarm query (every 1s).
      var upcomingCount = 0;
      for (final _ in engine.upcoming(pos + const Duration(seconds: 2))) {
        upcomingCount++;
        if (upcomingCount >= 32) break;
      }
      activeSum += upcomingCount;
    }
  }
  sw.stop();

  final totalUs = sw.elapsedMicroseconds;
  final usPerFrame = totalUs / frames;
  return 'DanmakuLayoutEngine (160Hz, $frames frames, ${comments.length} comments): '
      'total=${(totalUs / 1000).toStringAsFixed(2)} ms '
      'avg=${usPerFrame.toStringAsFixed(3)} us/frame (activeSum=$activeSum)';
}

String _benchCoverTintExtraction() {
  const width = 24;
  const height = 24;
  final rgba = Uint8List(width * height * 4);
  for (var i = 0; i < rgba.length; i += 4) {
    rgba[i] = 220;
    rgba[i + 1] = 110;
    rgba[i + 2] = 160;
    rgba[i + 3] = 255;
  }

  var sink = 0;
  for (var w = 0; w < 200; w++) {
    sink += extractMutedAmbientTintFromRgba(rgba, width, height) ?? 0;
  }

  const iterations = 10000;
  final sw = Stopwatch()..start();
  for (var i = 0; i < iterations; i++) {
    sink += extractMutedAmbientTintFromRgba(rgba, width, height) ?? 0;
  }
  sw.stop();

  final totalUs = sw.elapsedMicroseconds;
  return 'CoverTintSampler.extractMutedAmbientTintFromRgba (24x24): '
      'ops=$iterations total=${(totalUs / 1000).toStringAsFixed(2)} ms '
      'avg=${(totalUs / iterations).toStringAsFixed(3)} us/op (sink=$sink)';
}

Future<String> _benchThumbCacheHitAndMiss() async {
  final tempDir = await Directory.systemTemp.createTemp('vela_v0103_bench_');
  try {
    final cache = RecentThumbCache(
      maxEntries: 60,
      maxTotalBytes: RecentThumbCache.defaultMaxTotalBytes,
    );
    // Use invalid-key fast reject + tiny 1x1 PNG store into temp dir via
    // CoverTintSampler.sample missing-file / tiny-file path to avoid touching
    // real user app data dir.
    final sampler = CoverTintSampler(capacity: 32);
    // 1x1 valid PNG bytes
    final onePxPng = Uint8List.fromList(<int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
      0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
      0x54, 0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00,
      0x02, 0x00, 0x01, 0xE2, 0x21, 0xBC, 0x33, 0x00,
      0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
      0x42, 0x60, 0x82,
    ]);
    final files = <File>[];
    for (var i = 0; i < 8; i++) {
      final f = File('${tempDir.path}${Platform.pathSeparator}cover_$i.png');
      await f.writeAsBytes(onePxPng, flush: true);
      files.add(f);
    }

    // Warmup cache
    for (final f in files) {
      await sampler.sample(f);
    }

    const hitIterations = 400;
    final swHits = Stopwatch()..start();
    for (var i = 0; i < hitIterations; i++) {
      await sampler.sample(files[i % files.length]);
    }
    swHits.stop();

    // Benchmark RecentThumbCache invalid-key / non-null instance check
    const missIterations = 200;
    final missingFile = File('${tempDir.path}${Platform.pathSeparator}missing.jpg');
    final swMissing = Stopwatch()..start();
    for (var i = 0; i < missIterations; i++) {
      await sampler.sample(missingFile);
      await cache.store('invalid', (_) async => false);
    }
    swMissing.stop();

    return 'CoverTintSampler.sample (cacheHit x$hitIterations): '
        'total=${(swHits.elapsedMicroseconds / 1000).toStringAsFixed(2)} ms '
        'avg=${(swHits.elapsedMicroseconds / hitIterations).toStringAsFixed(3)} us/op | '
        'missing+reject (x$missIterations): '
        'total=${(swMissing.elapsedMicroseconds / 1000).toStringAsFixed(2)} ms '
        'avg=${(swMissing.elapsedMicroseconds / missIterations).toStringAsFixed(3)} us/op';
  } finally {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  }
}
