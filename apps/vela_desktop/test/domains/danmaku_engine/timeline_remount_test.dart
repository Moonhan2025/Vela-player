import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

Duration _ms(int n) => Duration(milliseconds: n);

DanmakuComment _row(int id, Duration time, {bool fixed = false}) =>
    DanmakuComment(
      id: '$id',
      sourceId: 's',
      text: 'row$id',
      timestamp: time,
      mode: fixed ? DanmakuMode.topFixed : DanmakuMode.scrollRtl,
      colorArgb: 0xffffffff,
    );

Future<VelaDanmakuPipeline> _load(List<DanmakuComment> rows) async {
  final pipeline = VelaDanmakuPipeline();
  addTearDown(pipeline.dispose);
  await pipeline.applyRemoteComments(
    episodeKey: 'e',
    label: '',
    serverLabel: '',
    serverUrl: '',
    sourceId: 's',
    comments: rows,
  );
  expect(pipeline.mergedComments, hasLength(rows.length));
  return pipeline;
}

DanmakuLayoutEngine _layout(
  List<DanmakuComment> rows,
  bool follow, {
  void Function()? measure,
  double top = 16,
}) => DanmakuLayoutEngine(
  comments: rows,
  canvasWidth: 900,
  canvasHeight: 500,
  measureWidth: (_, _) {
    measure?.call();
    return 60;
  },
  scrollDuration: _ms(4000),
  fixedDuration: _ms(4000),
  followPlaybackSpeed: follow,
  topPadding: top,
);

double _x(DanmakuLayoutEngine engine, DanmakuLayoutItem item) =>
    900 - (engine.animationTimeSec - item.startTimeSec) * item.velocity;

void main() {
  test(
    'queryWindowView prefix never borrows the full publication cursor',
    () async {
      final p = await _load([_row(0, Duration.zero), _row(1, _ms(500))]);
      final prefix = p.queryWindowView(Duration.zero, lookahead: Duration.zero);
      expect(prefix, hasLength(1));
      final layout = _layout(p.mergedComments, false);
      expect(layout.advance(_ms(1000)), hasLength(2));
      expect(_layout(prefix, false).advance(_ms(1000)).single.comment.id, '0');
      expect(_layout(p.mergedComments, false).advance(_ms(1000)), hasLength(2));
    },
  );

  test('a changed glyph width invalidates following lane choices', () {
    final rows = [_row(0, Duration.zero), _row(1, _ms(400))];
    DanmakuLayoutEngine build(double firstWidth) => DanmakuLayoutEngine(
      comments: rows,
      canvasWidth: 900,
      canvasHeight: 500,
      measureWidth: (text, _) => text == 'row0' ? firstWidth : 60,
      scrollDuration: _ms(4000),
      fixedDuration: _ms(4000),
      followPlaybackSpeed: false,
    );
    final before = build(60).advance(_ms(1000));
    expect(before.first.y, before.last.y);
    final after = build(200).advance(_ms(1000));
    expect(after, hasLength(2));
    expect(after.last.y, after.first.y + after.first.height);
  });

  for (final follow in [false, true]) {
    test('standalone list remount at a rate edge, follow=$follow', () {
      final rows = [_row(0, Duration.zero)];
      final keep = _layout(rows, follow)..advance(_ms(1000));
      keep.advance(_ms(1010), rate: 1.5);
      final rebuilt = _layout(rows, follow);
      final b = rebuilt.advance(_ms(1055), rate: 1.5).single;
      final a = keep.advance(_ms(1055), rate: 1.5).single;
      expect(_x(rebuilt, b), closeTo(follow ? 646.8 : 651.2, .000001));
      expect(_x(rebuilt, b), closeTo(_x(keep, a), .000001));
      expect(a.velocity, 240);
      final other = _layout([...rows], follow);
      final fresh = other.advance(_ms(1055), rate: 1.5).single;
      expect(_x(other, fresh), closeTo(follow ? 646.8 : 731.2, .000001));
    });

    test('standalone pipeline hidden interval, follow=$follow', () async {
      Future<double> run({int? changeAt, required bool remount}) async {
        final p = await _load([_row(0, Duration.zero)]);
        await p.updateFilter(
          p.filterConfig.copyWith(followPlaybackSpeed: follow),
        );
        var layout = _layout(p.mergedComments, follow)..advance(_ms(1000));
        p.setPlaybackRate(1.5);
        layout.advance(_ms(1750), rate: p.playbackRate);
        if (!remount && changeAt != null) {
          layout.advance(_ms(changeAt), rate: p.playbackRate);
        }
        p.setPlaybackRate(
          1.25,
          position: remount && changeAt != null ? _ms(changeAt) : null,
        );
        if (remount) layout = _layout(p.mergedComments, follow);
        final item = layout.advance(_ms(2625), rate: p.playbackRate).single;
        return _x(layout, item);
      }

      for (final (at, expected) in [
        (2500, 396.0),
        (2000, 380.0),
        (null, 372.0),
      ]) {
        final control = await run(changeAt: at, remount: false);
        final rebuilt = await run(changeAt: at, remount: true);
        expect(control, closeTo(follow ? 270.0 : expected, .000001));
        expect(rebuilt, closeTo(control, .000001));
      }
    });

    for (final count in [3, 4, 48, 49, 50, 60]) {
      test('chain $count first seek=${count == 3} follow=$follow', () async {
        final rate = count == 60 || count == 4 ? 1.25 : 1.0;
        Duration time(int t) =>
            _ms(follow || t < 1000 ? t : 1000 + ((t - 1000) * rate).round());
        final p = await _load([
          for (var i = 0; i < count; i++)
            _row(i, time(i * 3000), fixed: i != count - 1),
        ]);
        var measured = 0;
        DanmakuLayoutEngine build({double top = 16}) => _layout(
          p.mergedComments,
          follow,
          measure: () => measured++,
          top: top,
        );
        final kept = build();
        if (count == 3) p.markPlaybackSeek();
        kept.advance(_ms(count == 3 ? 4100 : 1000));
        for (var i = count == 3 ? 2 : 1; i < count; i++) {
          kept.advance(time(i * 3000 + 100), rate: rate);
        }
        final end = time((count - 1) * 3000 + 1100);
        final a = kept.advance(end, rate: rate).single;
        expect(a.y, closeTo(count == 49 ? 16 : 53.8, .000001));
        measured = 0;
        final rebuilt = build();
        final b = rebuilt.advance(end, rate: rate, seek: true).single;
        expect(measured, lessThanOrEqualTo(48));
        expect(b.comment.id, a.comment.id);
        expect(b.y, a.y);
        expect(_x(rebuilt, b), closeTo(_x(kept, a), .000001));
        expect(b.velocity, 240);
        expect(build(top: 108).advance(end, rate: rate).single.y, 108);
        p.markPlaybackSeek();
        final fresh = kept.advance(end, rate: rate).single;
        expect(fresh.y, 16);
        expect(
          kept.animationTimeSec,
          closeTo(end.inMicroseconds / 1e6 / (follow ? 1 : rate), .000001),
        );
      });
    }
  }
}
