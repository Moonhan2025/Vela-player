import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

DanmakuComment _comment(
  String id,
  int timeMs,
  String text, {
  String source = 'remote',
  DanmakuMode mode = DanmakuMode.scrollRtl,
  int color = 0xFFFFFFFF,
}) => DanmakuComment(
  id: id,
  sourceId: source,
  timestamp: Duration(milliseconds: timeMs),
  text: text,
  mode: mode,
  colorArgb: color,
);

Future<DanmakuLoadResult> _apply(
  VelaDanmakuPipeline pipeline,
  String source,
  List<DanmakuComment> comments,
) => pipeline.applyRemoteComments(
  episodeKey: 'episode',
  comments: comments,
  label: source,
  serverUrl: '',
  serverLabel: '',
  sourceId: source,
);

void main() {
  test('10k layout advances incrementally and seeks to the correct window', () {
    final comments = [
      for (var i = 0; i < 10000; i++) _comment('$i', i * 40, 'comment $i'),
    ];
    var measurements = 0;
    final engine = DanmakuLayoutEngine(
      comments: comments,
      canvasWidth: 1920,
      canvasHeight: 1080,
      scrollDuration: const Duration(seconds: 8),
      measureWidth: (text, size) {
        measurements++;
        return text.length * size * 0.6;
      },
    );

    for (var i = 0; i < 4000; i++) {
      engine.advance(Duration(milliseconds: i * 8));
    }
    final samples = <int>[];
    final watch = Stopwatch();
    for (var i = 4000; i < 14000; i++) {
      watch
        ..reset()
        ..start();
      engine.advance(Duration(milliseconds: i * 8));
      watch.stop();
      samples.add(watch.elapsedMicroseconds);
    }
    samples.sort();
    final p99 = samples[samples.length * 99 ~/ 100];
    // ignore: avoid_print
    print('10k danmaku layout: p99 ${p99 / 1000} ms, maximum ${samples.last / 1000} ms');
    expect(p99, lessThan(2000));

    final isolated = DanmakuLayoutEngine(
      comments: comments,
      canvasWidth: 1920,
      canvasHeight: 1080,
      scrollDuration: const Duration(milliseconds: 500),
      fixedDuration: const Duration(milliseconds: 500),
      measureWidth: (text, size) {
        measurements++;
        return text.length * size * 0.6;
      },
    );
    for (final target in [399900, 4200]) {
      final before = measurements;
      final position = Duration(milliseconds: target);
      final visible = isolated.advance(position, seek: true);
      expect(measurements - before, lessThan(15));
      expect(visible, isNotEmpty);
      expect(visible.every((item) => item.comment.timestamp <= position &&
          item.comment.timestamp > position - const Duration(milliseconds: 500)), isTrue);
      expect(isolated.upcoming(position + const Duration(milliseconds: 150)).first,
          same(comments[target ~/ 40 + 1]));
    }

    final burst = DanmakuLayoutEngine(
      comments: [
        for (var i = 0; i < 10000; i++) _comment('burst-$i', 9000, 'burst $i'),
      ],
      canvasWidth: 1920,
      canvasHeight: 1080,
      measureWidth: (_, _) {
        measurements++;
        return 250;
      },
    );
    final beforeBurst = measurements;
    expect(burst.advance(const Duration(seconds: 9), seek: true), isNotEmpty);
    expect(measurements - beforeBurst, lessThanOrEqualTo(48));
  });

  test('duration, display area, line height, and playback rate drive placement', () {
    DanmakuLayoutEngine build(bool follow) => DanmakuLayoutEngine(
      comments: [
        _comment('rolling', 1000, 'roll'),
        _comment('top', 1000, 'top', mode: DanmakuMode.topFixed),
        _comment('bottom', 1000, 'bottom', mode: DanmakuMode.bottomFixed),
      ],
      canvasWidth: 1200,
      canvasHeight: 600,
      displayAreaFraction: 0.15,
      laneHeight: 32,
      lineHeightScale: 1.8,
      topPadding: 0,
      bottomPadding: 0,
      measureWidth: (_, _) => 100,
      scrollDuration: const Duration(seconds: 3),
      fixedDuration: const Duration(seconds: 3),
      followPlaybackSpeed: follow,
    );
    final following = build(true);
    final constant = build(false);
    for (final engine in [following, constant]) {
      final items = engine.advance(const Duration(seconds: 1), rate: 2);
      expect(items.map((item) => item.comment.id), ['rolling', 'bottom']);
      expect(items.first.height, 26 * 1.8);
      expect(items.last.y, greaterThanOrEqualTo(510));
      expect(items.first.velocity, closeTo(1300 / 3, 0.001));
    }
    expect(following.advance(const Duration(seconds: 4), rate: 2), isEmpty);
    expect(constant.advance(const Duration(seconds: 4), rate: 2), isNotEmpty);
    expect(constant.advance(const Duration(seconds: 5), rate: 1), isNotEmpty);
    expect(constant.advance(const Duration(milliseconds: 5500), rate: 1), isEmpty);
  });


  test('script and burst changes rebuild XML, JSON and remote text without I/O', () async {
    final temp = await Directory.systemTemp.createTemp('vela_script_');
    addTearDown(() => temp.delete(recursive: true));
    final xml = File(p.join(temp.path, 'sample.xml'))
      ..writeAsStringSync('<i><d p="1,1,25,16777215">動畫</d></i>');
    final json = File(p.join(temp.path, 'sample.json'))
      ..writeAsStringSync('[{"timestampMs":2200,"text":"后续"}]');
    var requests = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://danmaku.example.test',
      httpClient: MockClient((request) async {
        requests++;
        return http.Response('{}', 200);
      }),
    );
    final pipeline = VelaDanmakuPipeline(
      sidecarClient: client,
      userDanmakuDir: temp.path,
    );
    addTearDown(pipeline.dispose);
    await pipeline.loadLocalOnly(episodeKey: 'episode', localSidecarPath: xml.path);
    await pipeline.attachLocalDanmakuFile(json.path);
    final rawRemote = [
      _comment('remote-word', 3200, '字幕組'),
      _comment('repeat-1', 6000, '哈哈哈哈！'),
      _comment('repeat-2', 7600, '哈哈哈'),
      _comment('repeat-3', 9200, '哈哈'),
    ];
    await _apply(pipeline, 'remote', rawRemote);
    var revision = pipeline.timelineRevision;
    expect(pipeline.mergedComments.map((c) => c.text).take(3), ['动画', '后续', '字幕组']);
    expect(pipeline.mergedComments.last.text, '哈哈哈哈！ ×3');
    expect(pipeline.mergeCountFor(pipeline.mergedComments.last.id), 3);

    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      scriptMode: DanmakuScriptMode.original,
      burstClusterEnabled: false,
    ));
    expect(pipeline.timelineRevision, ++revision);
    expect(pipeline.mergedComments.map((c) => c.text).take(3), ['動畫', '后续', '字幕組']);
    expect(pipeline.mergedComments.where((c) => c.text.contains(' ×')), isEmpty);

    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      scriptMode: DanmakuScriptMode.toTraditional,
    ));
    expect(pipeline.timelineRevision, ++revision);
    expect(pipeline.mergedComments.map((c) => c.text).take(3), ['動畫', '後續', '字幕組']);
    final beforeStyle = pipeline.mergedComments;
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(strokeWidth: 1.5));
    expect(pipeline.timelineRevision, ++revision);
    expect(pipeline.mergedComments, same(beforeStyle));

    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      scriptMode: DanmakuScriptMode.toSimplified,
      burstClusterEnabled: true,
    ));
    expect(pipeline.timelineRevision, ++revision);
    expect(pipeline.mergedComments.first.text, '动画');
    expect(pipeline.mergedComments.last.text, '哈哈哈哈！ ×3');
    expect(rawRemote.first.text, '字幕組');
    expect(requests, 0);
  });

  test('mode filters immediately hide only the disabled mode', () async {
    final pipeline = VelaDanmakuPipeline();
    addTearDown(pipeline.dispose);
    await _apply(pipeline, 'remote', [
      _comment('scroll', 1000, 'rolling'),
      _comment('reverse', 1100, 'reverse', mode: DanmakuMode.reverseScrollLtr),
      _comment('top', 1200, 'top', mode: DanmakuMode.topFixed),
      _comment('bottom', 1300, 'bottom', mode: DanmakuMode.bottomFixed),
    ]);
    for (final (filter, expected) in [
      (DanmakuFilterConfig.defaults.copyWith(showScroll: false), ['top', 'bottom']),
      (DanmakuFilterConfig.defaults.copyWith(showTop: false), ['scroll', 'reverse', 'bottom']),
      (DanmakuFilterConfig.defaults.copyWith(showBottom: false), ['scroll', 'reverse', 'top']),
    ]) {
      await pipeline.updateFilter(filter);
      expect(pipeline.mergedComments.map((comment) => comment.id), expected);
    }
  });

  test('aligns shifted sources, falls open for sparse data and honors manual zero', () async {
    final pipeline = VelaDanmakuPipeline();
    addTearDown(pipeline.dispose);
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      dedupStrength: DanmakuDedupStrength.off,
      burstClusterEnabled: false,
    ));
    final reference = <int>[
      for (final peak in [(8000, 13), (28000, 30), (42000, 9), (88000, 22)])
        for (var i = 0; i < peak.$2; i++) peak.$1 + 20 + i * 27,
    ];
    List<DanmakuComment> shifted(String source, int delay, [int? limit]) => [
      for (var i = 0; i < (limit ?? reference.length); i++)
        _comment('$source-$i', reference[i] + delay, '$source $i', source: source),
    ];
    await _apply(pipeline, 'reference', shifted('reference', 0));
    await _apply(pipeline, 'target', shifted('target', 6000));
    await _apply(pipeline, 'sparse', shifted('sparse', 2000, 3));

    Duration firstTime(String source) =>
        pipeline.mergedComments.firstWhere((c) => c.sourceId == source).timestamp;
    expect(firstTime('target'), firstTime('reference'));
    expect(pipeline.alignmentResults['target']!.appliedOffsetMs, -6000);
    expect(pipeline.alignmentResults['target']!.autoApplied, isTrue);
    expect(pipeline.alignmentResults['sparse']!.reason, 'insufficientSamples');
    expect(pipeline.alignmentResults['sparse']!.appliedOffsetMs, 0);

    await pipeline.setSourceOffset('target', Duration.zero);
    expect(firstTime('target') - firstTime('reference'), const Duration(seconds: 6));
    expect(pipeline.alignmentResults['target']!.manualOverride, isTrue);
    await _apply(pipeline, 'target', shifted('target', 6000));
    expect(pipeline.alignmentResults['target']!.appliedOffsetMs, 0);
    expect(pipeline.alignmentResults['target']!.manualOverride, isTrue);

    await pipeline.setSourceOffset('target', const Duration(milliseconds: -250));
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(autoAlignEnabled: false));
    expect(pipeline.alignmentResults['target']!.appliedOffsetMs, -250);
  });

  test('match ranks duration evidence above a larger comment pool', () async {
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://danmaku.example.test',
      httpClient: MockClient((request) async {
        final path = request.url.path;
        final data = switch (path) {
          '/api/v2/match' => {
            'isMatched': true,
            'matches': [
              {'episodeId': 1, 'animeTitle': 'Sky', 'durationMs': 80000},
              {'episodeId': 2, 'animeTitle': 'Sky', 'durationMs': 120000},
            ],
          },
          '/api/v2/comment/1' => {
            'comments': [
              for (var i = 0; i < 10; i++) {'p': '$i,1,16777215', 'm': 'large $i'},
            ],
          },
          _ => {'comments': [{'p': '1,1,16777215', 'm': 'duration match'}]},
        };
        return http.Response(jsonEncode(data), 200);
      }),
    );
    addTearDown(client.dispose);
    final result = await client.matchAndFetch(
      sourceId: 'remote',
      fileName: 'Sky.mkv',
      fallbackTitle: 'Sky',
      videoDurationSeconds: 120,
    );
    expect(result?.episodeId, 2);
    expect(result?.comments.single.text, 'duration match');
  });

  testWidgets('prewarms 150 ms ahead and defers work past the ten sprites per frame quota',
      (tester) async {
    final pipeline = VelaDanmakuPipeline();
    final position = ValueNotifier(const Duration(milliseconds: 849));
    addTearDown(pipeline.dispose);
    addTearDown(position.dispose);
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      dedupStrength: DanmakuDedupStrength.off, burstClusterEnabled: false,
    ));
    await _apply(pipeline, 'remote', [
      for (var i = 0; i < 24; i++) _comment('$i', 1000, 'prewarm $i'),
    ]);
    await tester.pumpWidget(_overlay(pipeline, position));
    final handle = _debug(tester);
    expect(handle.rasterCacheBytes, 0);

    for (final (time, jobs, total) in [(850, 10, 10), (851, 10, 20), (852, 4, 24)]) {
      position.value = Duration(milliseconds: time);
      await tester.pump();
      expect(handle.rasterizedLastFrame, jobs);
      expect(handle.spriteCacheLength, total);
    }
    position.value = const Duration(seconds: 1);
    await tester.pump();
    expect(handle.rasterizedLastFrame, 0);
    final images = handle.cachedImages;
    await pipeline.clear();
    expect(handle.rasterCacheBytes, 0);
    expect(images.every((image) => image.debugDisposed), isTrue);
  });

  testWidgets('enforces 24 MiB by pixel bytes, evicts LRU and disposes on style and DPR changes',
      (tester) async {
    final pipeline = VelaDanmakuPipeline();
    final position = ValueNotifier(const Duration(milliseconds: 850));
    addTearDown(pipeline.dispose);
    addTearDown(position.dispose);
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      durationSeconds: 3,
      fontScale: 2,
      dedupStrength: DanmakuDedupStrength.off,
      burstClusterEnabled: false,
    ));
    final long = List.filled(160, 'W').join();
    await _apply(pipeline, 'remote', [
      for (var i = 0; i < 21; i++)
        _comment('$i', 1000 + i * 3200, '$i $long', color: 0xFF12AB34),
    ]);
    await tester.pumpWidget(_overlay(pipeline, position, dpr: 4));
    final handle = _debug(tester);
    final first = handle.cachedImages.single;
    const cap = 24 * 1024 * 1024;
    var sumCreated = handle.rasterCacheBytes;
    var peakBytes = sumCreated;
    final firstBytes = sumCreated;
    var testedPromotion = false;
    for (var i = 1; i < 21; i++) {
      ui.Image? formerSecond;
      if (!testedPromotion && handle.rasterCacheBytes + firstBytes > cap) {
        formerSecond = handle.cachedImages[1];
        position.value = const Duration(milliseconds: 851);
        await tester.pump();
        expect(handle.cachedImages.last, same(first));
      }
      position.value = Duration(milliseconds: 850 + i * 3200);
      await tester.pump();
      final mostRecent = handle.cachedImages.last;
      sumCreated += mostRecent.width * mostRecent.height * 4;
      peakBytes = math.max(peakBytes, handle.rasterCacheBytes);
      expect(handle.rasterCacheBytes, lessThanOrEqualTo(cap));
      expect(handle.rasterCacheBytes, handle.cachedImages.fold<int>(
        0, (sum, image) => sum + image.width * image.height * 4,
      ));
      expect(mostRecent.debugDisposed, isFalse);
      if (formerSecond != null) {
        testedPromotion = true;
        expect(formerSecond.debugDisposed, isTrue);
        expect(first.debugDisposed, isFalse);
      }
    }
    expect(testedPromotion, isTrue);
    expect(sumCreated, greaterThan(cap));
    expect(peakBytes, greaterThan(cap * 0.70));
    expect(first.debugDisposed, isTrue);
    expect(handle.spriteCacheKeys.last, startsWith('20 '));

    final colored = handle.cachedImages;
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      monochromeWhite: true, strokeEnabled: false, strokeWidth: 4,
    ));
    expect(handle.rasterCacheBytes, 0);
    expect(colored.every((image) => image.debugDisposed), isTrue);
    await tester.pump();
    expect(handle.spriteCacheKeys.single, contains('|4294967295|'));
    final white = handle.cachedImages.single;
    final oldHeight = white.height;
    await tester.pumpWidget(_overlay(pipeline, position, dpr: 2));
    expect(white.debugDisposed, isTrue);
    expect(handle.cachedImages.single.height, lessThan(oldHeight));
    final remaining = handle.cachedImages.single;
    await tester.pumpWidget(const SizedBox.shrink());
    expect(remaining.debugDisposed, isTrue);
  });

  testWidgets(
      'windowed and fullscreen top padding keep danmaku inside the stage',
      (WidgetTester tester) async {
    final pipeline = VelaDanmakuPipeline();
    addTearDown(pipeline.dispose);
    await _apply(pipeline, 'remote', <DanmakuComment>[
      _comment(
        'top-fixed-1',
        2000,
        '顶部固定测试弹幕',
        mode: DanmakuMode.topFixed,
      ),
      _comment(
        'scroll-1',
        2000,
        '顶部滚动测试弹幕',
        mode: DanmakuMode.scrollRtl,
      ),
    ]);

    final position = ValueNotifier<Duration>(const Duration(seconds: 3));
    addTearDown(position.dispose);

    Widget overlay(double topPadding) =>
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(devicePixelRatio: 1),
          child: SizedBox(
            width: 1280,
            height: 720,
            child: DanmakuCanvasOverlay(
              repaintListenable: position,
              pipeline: pipeline,
              positionProvider: () => position.value,
              visible: true,
              opacity: 1.0,
              displayAreaFraction: 0.55,
              scaleWithScreen: false,
              topPadding: topPadding,
            ),
          ),
        ),
      );
    for (final padding in [28.0, 12.0]) {
      await tester.pumpWidget(overlay(padding));
      await tester.pump();
      final handle = _debug(tester);
      expect(handle.activeTopPadding, padding);
      expect(handle.firstActiveItemY, greaterThanOrEqualTo(padding));
    }
  });
}

Widget _overlay(
  VelaDanmakuPipeline pipeline,
  ValueNotifier<Duration> position, {
  double dpr = 1,
}) => Directionality(
  textDirection: TextDirection.ltr,
  child: MediaQuery(
    data: MediaQueryData(devicePixelRatio: dpr),
    child: DanmakuCanvasOverlay(
      repaintListenable: position,
      pipeline: pipeline,
      positionProvider: () => position.value,
      visible: true,
      opacity: 0.38,
      displayAreaFraction: 0.55,
      scaleWithScreen: false,
    ),
  ),
);

DanmakuCanvasOverlayDebugHandle _debug(WidgetTester tester) =>
    tester.state(find.byType(DanmakuCanvasOverlay)) as DanmakuCanvasOverlayDebugHandle;
