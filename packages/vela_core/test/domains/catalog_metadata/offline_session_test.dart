import 'dart:async';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

MediaItem item(String id, {String provider = 'source'}) => MediaItem(
  id: id,
  providerId: provider,
  kind: MediaSourceKind.localFile,
  displayTitle: 'Show $id',
  locator: 'episode-$id',
);

final class Viewer {
  Viewer(MetadataChain chain, {bool fresh = false}) {
    if (!fresh) {
      cached = const MetadataPatch('a', 'cached', cover: 'poster');
      progress = const Duration(seconds: 32);
      days.add('last sync');
    }
    session = OfflineSession(
      key: 'a',
      chain: chain,
      snapshot: () => (progress: progress, manualTitle: manual, cached: cached),
      commit: (p) {
        writes++;
        cached = p;
      },
      queue: () => PlaybackQueue(
        entries: [for (final i in chapters) PlaybackQueueEntry(item: i)],
        currentIndex: chapters.isEmpty ? -1 : active,
      ),
      calendar: () => days,
      searchIndex: (q) =>
          fresh ? [] : [chapters.first, item('3', provider: 'index')],
      searchSource: (q) => chapters.where((e) => e.displayTitle.contains(q)),
      open: (action) {
        opened.add(action);
        active = chapters.indexOf(action.item);
      },
      startDanmaku: danmaku.add,
    );
  }
  late final OfflineSession session;
  final days = <String>[];
  final chapters = [item('1'), item('2')];
  int active = 0, writes = 0;
  final opened = <ChapterAction>[];
  final danmaku = <MediaItem>[];
  MetadataPatch? cached;
  Duration progress = Duration.zero;
  String? manual;
}

void main() {
  test(
    'zero cache, reader error and timeout leave recovery in the right phase',
    () async {
      late void Function() fire;
      var calls = 0;
      final view = Viewer(
        MetadataChain(
          {
            MetadataSourceTier.bangumiPrimary: (_, _) {
              if (++calls == 1) throw StateError('reader');
              return Completer<MetadataPatch?>().future;
            },
          },
          alarm: (_, callback) {
            fire = callback;
            return () {};
          },
        ),
        fresh: true,
      );
      final session = view.session..lostNetwork();
      expect(session.missingMetadata, isTrue);
      expect(session.detailTitle, 'Show 1');
      await expectLater(session.recover(), throwsStateError);
      expect(session.phase, ConnectionPhase.online);
      final next = session.recover();
      fire();
      expect((await next).attempts.single.failure, MetadataFailure.timeout);
      expect(session.phase, ConnectionPhase.online);
      expect(view.writes, 0);
    },
  );
  test(
    'recover once and fill only missing fields in the latest snapshot',
    () async {
      final reply = Completer<MetadataPatch?>();
      var calls = 0;
      final v = Viewer(
        MetadataChain({
          MetadataSourceTier.localCache: (_, _) => fail('local on refresh'),
          MetadataSourceTier.bangumiPrimary: (_, _) {
            calls++;
            return reply.future;
          },
        }),
      );
      final s = v.session..lostNetwork();
      final a = s.recover(), b = s.recover();
      expect(s.phase, ConnectionPhase.recovering);
      v.cached = const MetadataPatch(
        'a',
        'edited',
        cover: 'current',
        synopsis: ' ',
      );
      v.manual = 'custom';
      v.progress = const Duration(seconds: 93);
      reply.complete(
        const MetadataPatch('a', 'new', cover: 'remote', synopsis: 'summary'),
      );
      await Future.wait([a, b]);
      expect((calls, v.writes), (1, 1));
      expect(
        (s.home!.title, s.home!.cover, s.home!.synopsis),
        ('edited', 'current', 'summary'),
      );
      expect(s.detailTitle, 'custom');
      expect(s.phase, ConnectionPhase.online);
      s.resume();
      expect(v.opened.single.position, v.progress);
    },
  );
  test(
    'disconnect within reader cancels refresh without stale commit',
    () async {
      late Viewer v;
      v = Viewer(
        MetadataChain({
          MetadataSourceTier.bangumiPrimary: (key, _) async {
            v.session.lostNetwork();
            return MetadataPatch(key, 'stale');
          },
        }),
        fresh: true,
      );
      final result = await v.session.recover();
      expect(v.session.phase, ConnectionPhase.offline);
      expect(v.writes, 0);
      expect(result.attempts.single.failure, MetadataFailure.cancelled);
    },
  );
  test('offline actions use current queue and independent danmaku', () {
    final v = Viewer(MetadataChain({}));
    final s = v.session;
    expect(s.poster(fileExists: false, cdnFailed: false), PosterMode.remote);
    s.lostNetwork();
    expect(s.calendarSnapshot, ['last sync']);
    expect(
      s.poster(fileExists: false, cdnFailed: false),
      PosterMode.placeholder,
    );
    expect(s.poster(fileExists: true, cdnFailed: true), PosterMode.cached);
    expect(s.search('Show').map((e) => e.id), ['1', '2', '3']);
    s.resume();
    s.loadDanmaku();
    s.autoNext();
    s.select(0);
    v.chapters[1] = item('2', provider: 'other');
    s.autoNext();
    v.chapters.clear();
    s.resume();
    s.select(0);
    s.autoNext();
    s.loadDanmaku();
    expect(v.danmaku.single.id, '1');
    expect(v.opened.map((a) => a.item.id), ['1', '2', '1']);
  });
}
