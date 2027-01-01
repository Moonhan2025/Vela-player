import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';

import 'stream_session_binding_test.dart' show streamFixtures;

void main() {
  final f = streamFixtures;
  for (final mode in [
    'auto',
    'manual',
    'cancel',
    'stop',
    'switch',
    'failure',
    'low memory',
    'enable low memory',
  ]) {
    test('production stream prefetch at 80%: $mode', () async {
      final sidecar = f.sidecar();
      final h = await f.start(sidecar: sidecar);
      addTearDown(h.close);
      final controller = h.controller;
      final session = controller.streamPlaybackSession;
      final pipeline = controller.danmakuPipeline as VelaDanmakuPipeline;
      final chapters = [
        f.chapter(catalogId: 801, episodeNumber: 1, title: '第二季 第1集'),
        if (mode == 'auto')
          f.chapter(
            catalogId: 803,
            episodeNumber: 2,
            title: '特典',
            nonMain: true,
            kind: StreamEpisodeKind.special,
          ),
        f.chapter(catalogId: 802, episodeNumber: 2, title: '第二季 第2集'),
        f.chapter(catalogId: 804, episodeNumber: 3, title: '第二季 第3集'),
      ];
      final rules = [f.rule(name: 'Alpha Rule', host: 'alpha')];
      if (mode == 'low memory') await controller.setLowMemoryMode(true);
      expect(
        (await f.open(h, f.intent(rules: rules, chapters: chapters))).opened,
        isTrue,
      );
      await f.wait(() => sidecar.requests.containsKey(1));
      sidecar.finish(1);
      await f.wait(() => pipeline.totalMergedCount > 0);
      final uri = h.backend.openRequests.single.uri;
      void progress(int seconds) =>
          h.backend.emitState(f.video(uri, Duration(seconds: seconds)));
      final before = h.server.requests.length;
      h.server.episodeName = '第二季 第2集';
      h.server.videoFile = 'prepared';
      progress(1151);
      await Future<void>.delayed(Duration.zero);
      expect(h.server.requests, hasLength(before));
      final hit = mode == 'auto' || mode == 'manual';
      final gate = Completer<void>();
      if (!hit) h.server.gate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      progress(1152);
      progress(1200);
      await Future<void>.delayed(Duration.zero);
      if (mode == 'low memory') {
        expect(h.server.requests, hasLength(before));
        expect(h.leases.issued, 1);
        return;
      }
      await f.wait(
        () => h.server.requests.length > before,
        reason: 'prefetch search',
      );
      expect(h.leases.issued, 1);
      expect(sidecar.requests.keys, [1]);
      expect(pipeline.mergedComments.single.text, 'episode 1');
      if (hit) {
        await f.wait(() => h.server.requests.length >= before + 2);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(h.server.requests.length, before + 2, reason: '80% only warms the directory');
        progress(1325);
        await f.wait(() => h.server.requests.last.uri.path.contains('/play/'));
        await Future<void>.delayed(Duration.zero);
        final prepared = h.server.requests.length;
        expect(prepared - before, 3);
        h.server.failSearch = true;
        h.server.videoFile = 'uncached';
        final next = controller.playNextLocalEpisode(
          silent: true,
          respectSkipNonMainFeature: mode == 'auto',
        );
        await f.wait(
          () => h.backend.openRequests.length == 2,
          reason: 'cached next episode',
        );
        h.backend.emitState(
          f.video(h.backend.openRequests.last.uri, const Duration(seconds: 1)),
        );
        await next;
        expect(h.server.requests, hasLength(prepared));
        expect(h.leases.grants.last.mediaUri.path, '/prepared/alpha.m3u8');
        expect(
          session.streamSessionBinding.lastStartupTiming?.preloadedHit,
          isTrue,
        );
        await f.wait(() => sidecar.requests.containsKey(2));
        sidecar.finish(2);
        await f.wait(
          () => pipeline.mergedComments.any((c) => c.text == 'episode 2'),
        );
        expect(pipeline.mergedComments.single.text, 'episode 2');
        return;
      }
      final token = h.server.lastCancellation!;
      expect(token.isCancelled, isFalse);
      Future<void>? pending;
      switch (mode) {
        case 'cancel':
          controller.cancelPendingStreamPlay();
        case 'stop':
          pending = controller.closeCurrentMedia();
        case 'switch':
          h.server.gate = null;
          h.server.episodeName = '第二季 第3集';
          pending = f
              .open(
                h,
                f.intent(
                  rules: rules,
                  chapters: chapters,
                  selected: chapters.last.episode,
                ),
              )
              .then((r) => expect(r.opened, isTrue));
        case 'failure':
          await session.streamSessionBinding.onPlaybackFailure(
            session.generation - 1,
          );
          expect(token.isCancelled, isFalse);
          pending = session.streamSessionBinding.onPlaybackFailure(
            session.generation,
          );
        case 'enable low memory':
          pending = controller.setLowMemoryMode(true);
      }
      await Future<void>.delayed(Duration.zero);
      expect(token.isCancelled, isTrue);
      gate.complete();
      await pending;
      if (mode == 'switch') {
        expect(
          controller.multiSourcePlayback.activeLogicalEpisode,
          chapters.last.episode,
        );
        sidecar.finish(3);
      }
    });
  }
}
