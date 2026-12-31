import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import '../../stream_session_binding_test.dart' show streamFixtures;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = streamFixtures;
  for (final failure in ['missing', 'present', 'transient', 'throw', 'unresolved']) {
    test('protected admission and reopen after partition read: $failure', () async {
      final client = MockClient((_) async => fail('Unexpected metadata request'));
      addTearDown(client.close);
      var faults = 0;
      var armed = false;
      final h = await f.start(
        bangumiSearchClient: HttpBangumiSearchClient(client: client),
        resolvePartitionStore: (repo) async {
          if (armed) {
            faults++;
            if (failure == 'unresolved') return null;
            if (failure == 'transient') armed = false;
            throw StateError('fixture read failure');
          }
          return repo;
        },
      );
      addTearDown(h.close);
      final chapter = f.chapter(catalogId: 810, episodeNumber: 10, title: 'S02E10');
      final rules = [f.rule(name: 'Alpha Rule', host: 'alpha')];
      final intent = f.intent(rules: rules, chapters: [chapter]);
      h.server.episodeName = chapter.displayTitle;
      final player = h.controller;
      final playback = player.multiSourcePlayback;
      final backend = h.backend;
      final missing = failure == 'missing';
      if (!missing) {
        expect((await f.open(h, intent)).opened, isTrue);
        final identity = playback.activePartitionIdentity!;
        await player.closeCurrentMedia();
        await playback.drainPendingCommits();
        final previous = await h.repo.readStreamProgress(identity);
        expect(await h.repo.writeStreamProgress(
          identity: identity, positionMs: 135000, durationMs: 1440000, watchedMs: 45000,
          completed: false, revision: 17, expectedRevision: previous?.revision ?? 0,
          updatedAt: DateTime.utc(2026, 12, 17, 12),
        ), isTrue);
        armed = failure != 'present';
        if (failure == 'throw' || failure == 'unresolved') {
          final count = backend.openRequests.length;
          final result = player.openStreamPlay(intent);
          var settled = false;
          final observed = result.whenComplete(() { settled = true; });
          await f.wait(() => backend.openRequests.length > count || settled);
          if (!settled) {
            final request = backend.openRequests.last;
            backend.emitState(f.video(request.uri, const Duration(milliseconds: 600)));
          }
          expect((await observed).opened, isFalse);
          expect(backend.openRequests, hasLength(count));
          expect(faults, 2);
          armed = false;
          await player.closeCurrentMedia();
          await playback.drainPendingCommits();
          final saved = await h.repo.readStreamProgress(identity);
          expect((saved?.positionMs, saved?.revision, saved?.watchedMs), (135000, 17, 45000));
        }
      }
      expect((await f.open(h, intent)).opened, isTrue);
      final identity = playback.activePartitionIdentity!;
      final request = backend.openRequests.last;
      final start = missing ? 0 : 135000;
      if (failure == 'transient') expect(faults, 1);
      expect(request.startPosition.inMilliseconds, start);
      h.elapsedMs = 10000;
      final end = start + 10600;
      backend.emitState(f.video(request.uri, Duration(milliseconds: end)));
      await player.closeCurrentMedia();
      await playback.drainPendingCommits();
      final saved = await h.repo.readStreamProgress(identity);
      expect((saved?.positionMs, saved?.revision), (end, missing ? 1 : 18));
      expect(player.recentWatch, isEmpty);
      expect((await f.open(h, intent)).opened, isTrue);
      expect(backend.openRequests.last.startPosition.inMilliseconds, end);
      await player.closeCurrentMedia();
    });
  }

  for (final number in [10, 11]) {
    test('failed admission preserves live episode 10 while requesting $number', () async {
      var armed = false, faults = 0;
      final client = MockClient((_) async => fail('Unexpected metadata request'));
      addTearDown(client.close);
      final h = await f.start(
        bangumiSearchClient: HttpBangumiSearchClient(client: client),
        resolvePartitionStore: (repo) async {
          if (armed) { faults++; throw StateError('read refused'); }
          return repo;
        },
      );
      addTearDown(h.close);
      final rules = [f.rule(name: 'Alpha Rule', host: 'alpha')];
      final player = h.controller;
      final playback = player.multiSourcePlayback;
      final chapter = f.chapter(catalogId: 810, episodeNumber: 10, title: 'S02E10');
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, f.intent(rules: rules, chapters: [chapter]))).opened, isTrue);
      final key = playback.activePartitionIdentity!;
      final uri = h.backend.openRequests.single.uri;
      final generation = player.streamPlaybackSession.generation;
      h.elapsedMs = 10000;
      h.backend.emitState(f.video(uri, const Duration(milliseconds: 10600)));
      await playback.drainPendingCommits();
      final next = f.chapter(catalogId: 800 + number, episodeNumber: number, title: 'S02E$number');
      h.server.episodeName = next.displayTitle;
      armed = true;
      final result = await player.openStreamPlay(f.intent(rules: rules, chapters: [next]));
      armed = false;
      expect(result.opened, isFalse);
      expect(h.backend.openRequests, hasLength(1));
      final fg = player.playbackState.currentUri == uri;
      final same = generation == player.streamPlaybackSession.generation;
      final own = playback.activePartitionIdentity == key;
      h.elapsedMs = 20000;
      h.backend.emitState(f.video(uri, const Duration(milliseconds: 20600)));
      await playback.drainPendingCommits();
      final position = player.playbackState.position.inMilliseconds;
      await player.closeCurrentMedia();
      await playback.drainPendingCommits();
      final saved = await h.repo.readStreamProgress(key);
      expect((faults, fg, same, own, position, saved?.positionMs), (2, true, true, true, 20600, 20600));
    });
  }
}
