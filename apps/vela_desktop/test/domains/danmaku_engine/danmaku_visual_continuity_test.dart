import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session/session_lifecycle.dart' show VelaToastKind;
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

Duration _ms(int n) => Duration(milliseconds: n);

Future<void> _load(VelaDanmakuPipeline pipeline, String episode) async {
  await pipeline.applyRemoteComments(
    episodeKey: episode,
    label: '',
    serverLabel: '',
    serverUrl: '',
    sourceId: 's',
    comments: [
      for (final ms in [0, 1015, 1020, 40000])
        DanmakuComment(
          id: '$ms', sourceId: 's', timestamp: _ms(ms), text: '$ms',
          mode: DanmakuMode.scrollRtl, colorArgb: 0xffffffff,
        ),
    ],
  );
}

DanmakuLayoutEngine _build(VelaDanmakuPipeline p, bool follow) =>
    DanmakuLayoutEngine(
      comments: UnmodifiableListView(p.mergedComments),
      canvasWidth: 900, canvasHeight: 500,
      measureWidth: (_, _) => 60,
      scrollDuration: _ms(4000),
      followPlaybackSpeed: follow,
    );

void main() {
  for (final follow in [false, true]) {
    test('PLL remount and retention match at 240 px/s follow=$follow', () async {
      final p = VelaDanmakuPipeline();
      addTearDown(p.dispose);
      await _load(p, 'e1');
      final pll = PlaybackClockPll();
      void sync(int t, Duration at) => pll.hardSync(
        position: at, monotonicElapsedUs: t * 1000,
        rate: p.playbackRate, isPlaying: true, duration: _ms(60000),
      );
      sync(0, _ms(1000));
      final keep = _build(p, follow);
      var remount = _build(p, follow);
      final deltas = <double>[];
      for (int t = 0; t <= 90; t += 10) {
        final at = pll.positionAt(t * 1000);
        if (t == 10 || t == 80) {
          p.setPlaybackRate(t == 10 ? 1.5 : 1);
          sync(t, at);
        }
        if (t == 40 || t == 90) remount = _build(p, follow);
        final rebuilt = remount.advance(at, rate: p.playbackRate, seek: t == 40 || t == 90);
        final kept = keep.advance(at, rate: p.playbackRate);
        expect(rebuilt.length, kept.length);
        for (var i = 0; i < kept.length; i++) {
          final a = kept[i], b = rebuilt[i];
          expect(b.comment.id, a.comment.id);
          expect(b.y, a.y);
          expect(b.velocity, a.velocity);
          expect(a.velocity, 240);
          final x1 = 900 - (keep.animationTimeSec - a.startTimeSec) * a.velocity;
          final x2 = 900 - (remount.animationTimeSec - b.startTimeSec) * b.velocity;
          if (i == 0 && t == 40) {
            expect(x1, closeTo(follow ? 646.8 : 651.2, .000001));
          }
          deltas.add((x2 - x1).abs());
        }
      }
      expect(deltas, everyElement(lessThan(.000001)));
    });
  }

  test('seek, new session, independent pipeline and empty timeline reset', () async {
    final p = VelaDanmakuPipeline(), other = VelaDanmakuPipeline();
    addTearDown(p.dispose);
    addTearDown(other.dispose);
    expect(_build(p, false).advance(_ms(1000)), isEmpty);
    await _load(p, 'e1');
    await _load(other, 'e1');
    void vary() => _build(p, false)
      ..advance(_ms(1000))
      ..advance(_ms(1010), rate: 1.5);
    double age(VelaDanmakuPipeline m) {
      final engine = _build(m, false);
      final row = engine.advance(_ms(1055), rate: 1.5, seek: true).first;
      return engine.animationTimeSec - row.startTimeSec;
    }
    vary();
    expect(age(other), closeTo(1.055 / 1.5, .000001));
    p.markPlaybackSeek();
    expect(age(p), closeTo(1.055 / 1.5, .000001));
    vary();
    await _load(p, 'e2');
    expect(age(p), closeTo(1.055 / 1.5, .000001));
  });

  test('reordered source keeps all fields and resets fixed age', () async {
    final p = VelaDanmakuPipeline();
    addTearDown(p.dispose);
    await _load(p, 'e1');
    _build(p, false)
      ..advance(_ms(1000))
      ..advance(_ms(1010), rate: 1.5);
    const first = DanmakuComment(
      id: 'first', sourceId: 's', timestamp: Duration.zero, text: 'sample',
      mode: DanmakuMode.reverseScrollLtr, colorArgb: 0xff998877,
      fontSize: 26, isSelf: true,
    );
    await p.applyRemoteComments(
      episodeKey: 'e1', label: '', serverLabel: '', serverUrl: '', sourceId: 's',
      comments: [p.mergedComments.last, first],
    );
    final row = p.mergedComments.first;
    expect(row.id, first.id);
    expect(row.sourceId, first.sourceId);
    expect(row.timestamp, first.timestamp);
    expect(row.text, first.text);
    expect(row.mode, first.mode);
    expect(row.colorArgb, first.colorArgb);
    expect(row.fontSize, first.fontSize);
    expect(row.isSelf, first.isSelf);
    final layout = _build(p, false);
    final active = layout.advance(_ms(1055), rate: 1.5).single;
    expect(layout.animationTimeSec - active.startTimeSec,
        closeTo(1.055 / 1.5, .000001));
  });

  test('remount retains the lane after its original blocker expires', () async {
    final p = VelaDanmakuPipeline();
    addTearDown(p.dispose);
    await p.applyRemoteComments(
      episodeKey: 'e', label: '', serverLabel: '', serverUrl: '', sourceId: 's',
      comments: [
        for (final (id, at, mode) in [
          ('A', 0, DanmakuMode.topFixed), ('B', 3000, DanmakuMode.scrollRtl),
        ])
          DanmakuComment(id: id, sourceId: 's', timestamp: _ms(at), text: id,
              mode: mode, colorArgb: 0xffffffff),
      ],
    );
    DanmakuLayoutEngine build() => DanmakuLayoutEngine(
      comments: p.mergedComments, canvasWidth: 900, canvasHeight: 500,
      measureWidth: (_, _) => 60, scrollDuration: _ms(4000),
      fixedDuration: _ms(4000), followPlaybackSpeed: false,
    );
    final kept = build()..advance(_ms(1000));
    final start = kept.advance(_ms(3100), rate: 1.5);
    expect(start.last.y, start.first.y + start.first.height);
    final b = kept.advance(_ms(5650), rate: 1.5).single;
    final replay = build().advance(_ms(5650), rate: 1.5).single;
    expect(b.comment.text, 'B');
    expect(replay.y, b.y);
    expect(replay.startTimeSec, b.startTimeSec);
    expect(replay.velocity, 240);
    final limited = build().advance(_ms(5650), rate: 1.5, maxCandidates: 1);
    expect(limited.single.comment.text, 'B');
    p.markPlaybackSeek();
    final reset = build().advance(_ms(6100), rate: 1.5).single;
    expect(reset.y, 16);
  });

  test('remount recovers an expired chain without partial prefix replay', () async {
    final p = VelaDanmakuPipeline();
    addTearDown(p.dispose);
    await p.applyRemoteComments(
      episodeKey: 'e', label: '', serverLabel: '', serverUrl: '', sourceId: 's',
      comments: [
        for (final (id, at, mode) in [
          ('A', 0, DanmakuMode.topFixed), ('B', 3000, DanmakuMode.topFixed),
          ('C', 6000, DanmakuMode.scrollRtl),
        ])
          DanmakuComment(id: id, sourceId: 's', timestamp: _ms(at), text: id,
              mode: mode, colorArgb: 0xffffffff),
      ],
    );
    DanmakuLayoutEngine build() => DanmakuLayoutEngine(
      comments: p.mergedComments, canvasWidth: 900, canvasHeight: 500,
      measureWidth: (_, _) => 60, scrollDuration: _ms(4000),
      fixedDuration: _ms(4000), followPlaybackSpeed: false,
    );
    final kept = build()
      ..advance(_ms(1000))
      ..advance(_ms(3100))
      ..advance(_ms(6100));
    final c = kept.advance(_ms(7100)).single;
    expect(c.comment.text, 'C');
    expect(c.y, 16);
    for (final budget in [48, 3, 2, 1]) {
      final row = build().advance(_ms(7100), maxCandidates: budget).single;
      expect(row.comment.id, c.comment.id);
      expect(row.y, c.y, reason: 'candidate budget = $budget');
    }
  });

  test('hidden coordinator samples the position at the actual rate change', () async {
    Future<(double, int)> run(bool hide, int at) async {
      final p = VelaDanmakuPipeline();
      addTearDown(p.dispose);
      var reads = 0;
      final session = DanmakuSessionCoordinator(
        danmakuPipeline: p,
        mediaProvider: LocalFileMediaSourceProvider(
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
        ),
        readSession: () => (
          generation: 1, item: null, identity: null, visible: true,
          playback: const PlaybackState(status: PlaybackStatus.playing),
        ),
        readDisplayInfo: (_, _) => null,
        readInterpolatedPosition: () { reads++; return _ms(at); },
        seekTo: (_) async {},
        publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
        onChanged: () {},
        persistToDisk: false,
      );
      await p.updateFilter(p.filterConfig.copyWith(followPlaybackSpeed: false));
      await p.applyRemoteComments(
        episodeKey: 'e', label: '', serverLabel: '', serverUrl: '', sourceId: 's',
        comments: [const DanmakuComment(
          id: 'a', sourceId: 's', timestamp: Duration.zero, text: 'a',
          mode: DanmakuMode.scrollRtl, colorArgb: 0xffffffff,
        )],
      );
      var engine = _build(p, false)..advance(_ms(1000));
      p.setPlaybackRate(1.5);
      engine.advance(_ms(1750), rate: p.playbackRate);
      if (hide) {
        session.toggleDanmakuVisible();
      } else {
        engine.advance(_ms(at), rate: p.playbackRate);
      }
      expect(reads, 0);
      p.setPlaybackRate(1.25);
      p.setPlaybackRate(1.25);
      p.setPlaybackRate(double.nan);
      if (hide) {
        session.toggleDanmakuVisible();
        engine = _build(p, false);
      }
      final item = engine.advance(_ms(2625), rate: p.playbackRate).single;
      final x = 900 - (engine.animationTimeSec - item.startTimeSec) * item.velocity;
      session.toggleDanmakuVisible();
      p.markPlaybackSeek();
      p.setPlaybackRate(1);
      final restart = _build(p, false)..advance(_ms(2625));
      expect(restart.animationTimeSec, 2.625);
      session.dispose();
      p.setPlaybackRate(1.5);
      return (x, reads);
    }

    for (final (at, expected) in [(2500, 396.0), (2000, 380.0)]) {
      final control = await run(false, at);
      final hidden = await run(true, at);
      expect(control.$1, closeTo(expected, .000001));
      expect(hidden.$1, closeTo(control.$1, .000001));
      expect(control.$2, 0);
      expect(hidden.$2, 1);
    }
  });
}
