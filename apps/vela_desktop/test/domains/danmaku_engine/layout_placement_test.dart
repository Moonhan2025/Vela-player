import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';

DanmakuComment _entry(String id, DanmakuMode mode, {bool self = false}) =>
    DanmakuComment(
      id: id,
      sourceId: 'local',
      timestamp: Duration.zero,
      text: id,
      mode: mode,
      colorArgb: 0xffffffff,
      isSelf: self,
    );

void main() {
  test('busy lanes keep callback order and reserve self placement', () {
    final calls = <String>[];
    final engine = DanmakuLayoutEngine(
      comments: [
        _entry('top', DanmakuMode.topFixed),
        _entry('bottom', DanmakuMode.bottomFixed),
        _entry('blocked', DanmakuMode.scrollRtl),
        _entry('own', DanmakuMode.bottomFixed, self: true),
      ],
      canvasWidth: 400,
      canvasHeight: 80,
      displayAreaFraction: 1,
      topPadding: 0,
      bottomPadding: 0,
      laneHeight: 40,
      baseFontSize: 20,
      lineHeightScale: 1,
      mergeCountFor: (id) {
        calls.add('merge:$id');
        return 2;
      },
      hasFormattedBurst: (id) {
        calls.add('burst:$id');
        return id == 'bottom';
      },
      measureWidth: (text, font) {
        calls.add('width:$text');
        return font * text.length;
      },
    );
    final visible = engine.advance(Duration.zero);
    expect(visible.map((e) => e.comment.id), ['top', 'bottom', 'own']);
    expect(visible.map((e) => e.y), [0, 40, 40]);
    expect(visible.map((e) => e.mergeCount), [2, 2, 1]);
    expect(calls, [
      'merge:top',
      'burst:top',
      'width:topx2',
      'merge:bottom',
      'burst:bottom',
      'width:bottom',
      'merge:blocked',
      'burst:blocked',
      'width:blockedx2',
      'burst:own',
      'width:own',
    ]);
  });

  test('expired and replayed items never share paint or sprite state', () {
    final engine = DanmakuLayoutEngine(
      comments: [_entry('first', DanmakuMode.scrollRtl)],
      canvasWidth: 1000,
      canvasHeight: 500,
      measureWidth: (_, _) => 90,
    );
    final original = engine.advance(Duration.zero).single
      ..cachedSprite = Object()
      ..cachedSpriteEpoch = 77
      ..lastPaintedFrame = 8
      ..paintedBottom = 40
      ..paintedRight = 70;
    expect(engine.hitTestPainted(1, 1, frameSeq: 8), same(original));
    expect(
      engine.advance(const Duration(milliseconds: 100)).single,
      same(original),
    );
    expect(engine.advance(DanmakuLayoutEngine.defaultScrollDuration), isEmpty);
    expect(engine.hitTestPainted(1, 1, frameSeq: 8), isNull);
    final replay = engine.advance(Duration.zero, seek: true).single;
    expect(replay, isNot(same(original)));
    expect(replay.cachedSprite, isNull);
    expect(replay.cachedSpriteEpoch, 0);
    expect(replay.lastPaintedFrame, -1);
    expect(original.cachedSpriteEpoch, 77);
    expect(engine.hitTestPainted(1, 1, frameSeq: 8), isNull);
  });

  for (final mode in [DanmakuMode.topFixed, DanmakuMode.bottomFixed]) {
    test('$mode revisits the first blocker after filling a vacated row', () {
      var measured = 0;
      final engine = DanmakuLayoutEngine(
        comments: [
          for (var i = 0; i < 6; i++)
            DanmakuComment(
              id: '$i',
              sourceId: 'local',
              timestamp: Duration(seconds: i < 2 ? i : 5),
              text: 'row $i',
              mode: mode,
              colorArgb: 0xffffffff,
              isSelf: i == 5,
              fontSize: 25,
            ),
        ],
        canvasWidth: 320,
        canvasHeight: 60,
        displayAreaFraction: 1,
        laneHeight: 20,
        baseFontSize: 10,
        topPadding: 0,
        bottomPadding: 0,
        measureWidth: (_, _) {
          measured++;
          return 80;
        },
      );
      engine.advance(Duration.zero);
      final survivor = engine.advance(const Duration(seconds: 1)).last;
      // Item 2 fills the expired row. Item 3 must revisit the earlier
      // survivor in the middle row before it can take the last row.
      final active = engine.advance(const Duration(seconds: 5));
      expect(measured, 6);
      expect(active.first, same(survivor));
      expect(active.map((e) => e.comment.id), ['1', '2', '3', '5']);
      expect(
        active.map((e) => e.y),
        mode == DanmakuMode.topFixed ? [20, 0, 40, 0] : [20, 40, 0, 40],
      );
      for (final item in active) {
        item
          ..lastPaintedFrame = 5
          ..paintedTop = item.y
          ..paintedRight = item.width
          ..paintedBottom = item.y + item.height;
      }
      final hit = engine.hitTestPainted(1, active.last.y + 1, frameSeq: 5);
      expect(hit, same(active.last));
    });
  }
}
