import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart' show StreamPlayAssetEvidence;
import 'package:vela_desktop/src/storage/index.dart';

import '../../stream_session_binding_test.dart' show streamFixtures;

void main() {
  final f = streamFixtures;
  final chapter = f.chapter(catalogId: 810, episodeNumber: 10, title: '第二季 第10集');
  final intent = f.intent(rules: [f.rule(name: 'Alpha Rule', host: 'alpha')], chapters: [chapter]);

  const play = PlaybackStatus.playing;
  // Name, starting position, target, rejection, early sample, status,
  // later sample before settlement, sample after settlement, final oracle.
  for (final (name, start, target, reject, early, status, next, after, expected) in [
    ('baseline', 115000, null, false, null, play, null, null, 115000),
    ('reject empty', 115000, 106000, true, null, play, null, null, 115000),
    ('reject early', 115000, 106000, true, 106000, play, null, null, 115000),
    ('reject paused', 115000, 106000, true, 106000, PlaybackStatus.paused, null, null, 115000),
    ('reject near', 115000, 106000, true, 106200, play, null, null, 115000),
    ('reject buffering', 115000, 106000, true, 106000, PlaybackStatus.buffering, null, null, 115000),
    ('reject forward', 115000, 124000, true, 124000, play, null, null, 115000),
    ('success early', 115000, 106000, false, 106000, play, null, null, 106000),
    ('success late', 115000, 106000, false, null, play, null, 106000, 106000),
    ('reject then advance', 115000, 106000, true, 106000, play, 115200, null, 115200),
    ('natural', 105800, null, false, null, play, null, 106000, 106000),
    ('natural in flight', 105800, 106000, true, 106000, play, null, null, 106000),
    ('natural after rejection', 105800, 106000, true, null, play, null, 106000, 106000),
  ]) {
    test('first explicit seek confirmation: $name', () async {
      final h = await f.start();
      addTearDown(h.close);
      final player = h.controller;
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, intent, position: (_) => Duration(milliseconds: start))).opened, isTrue);
      final request = h.backend.openRequests.single;
      final key = player.multiSourcePlayback.activePartitionIdentity!;
      final generation = player.streamPlaybackSession.generation;
      expect(request.startPosition, Duration.zero);
      expect(key.episode, chapter.episode);
      await player.multiSourcePlayback.drainPendingCommits();
      expect(await h.repo.readStreamProgress(key), isNull);
      int live() => player.playbackState.position.inMilliseconds;
      expect(live(), start);
      void emit(int ms, [PlaybackStatus state = play]) {
        if (ms == start + 200) h.elapsedMs = 200;
        h.backend.emitState(f.video(request.uri, Duration(milliseconds: ms)).copyWith(status: state));
      }
      var provisional = live();
      var provisionalStatus = player.playbackState.status;
      if (target != null) {
        final failure = StateError('FIRST backend rejection');
        if (reject) h.backend.seekFailure = failure;
        final command = player.seekTo(Duration(milliseconds: target), exact: true);
        final settled = reject ? expectLater(command, throwsA(same(failure))) : command;
        if (early != null) emit(early, status);
        provisional = live();
        provisionalStatus = player.playbackState.status;
        if (next != null) emit(next);
        await settled;
        h.backend.seekFailure = null;
      }
      final settledPosition = live();
      if (after != null) emit(after);
      await player.multiSourcePlayback.drainPendingCommits();
      final beforeClose = live();
      final sameOwner = player.streamPlaybackSession.generation == generation &&
          player.multiSourcePlayback.activePartitionIdentity == key;
      await player.closeCurrentMedia();
      final end = await h.repo.readStreamProgress(key);
      final resume = await h.repo.readStreamContinueProgress(key.episode, originalSource: key.sourceKey);
      final opened = await f.open(h, intent);
      final reopened = h.backend.openRequests.last.startPosition.inMilliseconds;
      await player.closeCurrentMedia();
      final observed = (beforeClose, end?.positionMs, resume?.positionMs, reopened);
      expect(sameOwner, isTrue);
      expect(opened.opened, isTrue);
      expect(observed, (expected, expected, expected, expected));
      expect(end?.completed, isFalse);
      if (early != null) {
        expect(provisionalStatus, status);
        if ((early - start).abs() > 500) expect(provisional, start);
      }
      if (after == null) expect(settledPosition, expected);
    });
  }

  for (final action in ['cancel', 'error', 'close', 'no progress']) {
    test('unverified S02E10 preserves every bookmark field on $action and late output', () async {
      final h = await f.start();
      addTearDown(h.close);
      final player = h.controller;
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, intent)).opened, isTrue);
      final key = player.multiSourcePlayback.activePartitionIdentity!;
      expect(key.episode, chapter.episode);
      await player.closeCurrentMedia();
      final original = await h.repo.readStreamProgress(key);
      final rewind = action == 'no progress';
      expect(await h.repo.writeStreamProgress(
        identity: key,
        positionMs: 135000,
        durationMs: 1440000,
        watchedMs: 45000,
        completed: false,
        revision: 17,
        expectedRevision: original?.revision ?? 0,
        updatedAt: DateTime.utc(2026, 12, 17, 11, rewind ? 50 : 59),
      ), isTrue);
      Future<Object> snapshot() async {
        final row = (await h.repo.readStreamProgress(key))!;
        return (row.revision, row.positionMs, row.watchedMs, row.durationMs, row.updatedAt, row.completed,
          row.bindingRevision, row.timelineRef, await player.workspaceLibrary.lastOpened(key.episode),
          player.recentWatch.map((e) => (e.episodeKey, e.lastPosition, e.lastOpenedAt)).join('|'));
      }
      final before = await snapshot();
      final pending = player.openStreamPlay(intent);
      await f.wait(() => h.backend.openRequests.length == 2 && player.streamPlaybackSession.isOpen);
      final request = h.backend.openRequests.last;
      expect(request.startPosition.inMilliseconds, rewind ? 130000 : 135000);
      final generation = player.streamPlaybackSession.generation;
      final binding = player.streamPlaybackSession.streamSessionBinding;
      final uri = request.uri;
      if (rewind) {
        h.backend.emitState(f.video(uri, request.startPosition));
      } else {
        h.backend.emitState(f.video(uri, request.startPosition, tracks: []));
        h.elapsedMs = 31000;
        h.backend.emitState(f.video(uri, const Duration(seconds: 166), tracks: []));
      }
      await player.multiSourcePlayback.drainPendingCommits();
      final opened = await snapshot();
      if (action == 'cancel') {
        player.cancelPendingStreamPlay();
      } else if (action == 'error') {
        h.backend.emitState(PlaybackState(status: PlaybackStatus.error, currentUri: uri, errorMessage: 'bad video'));
      } else {
        await player.closeCurrentMedia();
      }
      expect((await pending).opened, isFalse);
      await f.wait(() => !player.streamPlaybackSession.isOpen);
      await binding.onVerifiedOutput(generation);
      await player.multiSourcePlayback.onPlaybackState(generation, f.video(uri, const Duration(seconds: 200)));
      await player.multiSourcePlayback.drainPendingCommits();
      final after = await snapshot();
      expect([opened, after], [before, before]);
      expect((await f.open(h, intent)).opened, isTrue);
      expect(h.backend.openRequests.last.startPosition, request.startPosition);
      await player.closeCurrentMedia();
      if (rewind) {
        // Closing within the rewind interval must not move the bookmark back.
        expect((await h.repo.readStreamProgress(key))!.positionMs, 135000);
        expect((await f.open(h, intent, position: (_) => const Duration(seconds: 145))).opened, isTrue);
        await player.closeCurrentMedia();
        expect((await h.repo.readStreamProgress(key))!.positionMs, 145000);
        final replay = f.intent(rules: intent.rules, chapters: [chapter], startPositionMs: 0);
        expect((await f.open(h, replay, position: (_) => const Duration(seconds: 3))).opened, isTrue);
        expect(h.backend.openRequests.last.startPosition, Duration.zero);
        await player.closeCurrentMedia();
        expect((await h.repo.readStreamProgress(key))!.positionMs, 3000);
      }
    });
  }

  for (final mode in ['short', 'close', 'eof', 'threshold eof']) {
    test('one exact terminal save for verified S02E10 $mode', () async {
      final h = await f.start();
      addTearDown(h.close);
      final player = h.controller;
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, intent, position: (_) => const Duration(seconds: 1))).opened, isTrue);
      final key = player.multiSourcePlayback.activePartitionIdentity!;
      final uri = h.backend.openRequests.single.uri;
      final eof = mode.endsWith('eof');
      final seconds = mode == 'short' || mode == 'threshold eof' ? 11 : 32;
      h.elapsedMs = (seconds - 1) * 1000;
      h.backend.emitState(f.video(uri, Duration(seconds: seconds)));
      await player.multiSourcePlayback.drainPendingCommits();
      final start = (await h.repo.readStreamProgress(key))?.revision ?? 0;
      if (eof) {
        h.elapsedMs = 32000;
        await player.multiSourcePlayback.onPlaybackState(player.streamPlaybackSession.generation,
            f.video(uri, const Duration(seconds: 33)).copyWith(status: PlaybackStatus.completed));
      }
      await player.closeCurrentMedia();
      final row = (await h.repo.readStreamProgress(key))!;
      expect((row.revision - start, row.positionMs, row.completed), (1, eof ? 33000 : seconds * 1000, eof));
      if (!eof) {
        expect((await f.open(h, intent)).opened, isTrue);
        expect(h.backend.openRequests.last.startPosition.inMilliseconds, seconds * 1000);
        await player.closeCurrentMedia();
      }
    });
  }
  for (final confirm in [false, true]) {
    test('same partition replacement keeps outgoing final sample, confirmed=$confirm', () async {
      final h = await f.start();
      addTearDown(h.close);
      final player = h.controller;
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, intent, position: (_) => const Duration(seconds: 1))).opened, isTrue);
      final key = player.multiSourcePlayback.activePartitionIdentity!;
      final uri = h.backend.openRequests.single.uri;
      h.elapsedMs = 31000;
      h.backend.emitState(f.video(uri, const Duration(seconds: 32)));
      await player.multiSourcePlayback.drainPendingCommits();
      final periodic = (await h.repo.readStreamProgress(key))!;
      expect(periodic.positionMs, 32000);
      h.elapsedMs = 34000;
      h.backend.emitState(f.video(uri, const Duration(seconds: 35)));
      final pending = player.openStreamPlay(intent);
      await f.wait(() => h.backend.openRequests.length == 2 && player.streamPlaybackSession.isOpen);
      final next = h.backend.openRequests.last;
      expect(next.startPosition.inMilliseconds, 35000);
      await player.multiSourcePlayback.drainPendingCommits();
      final saved = (await h.repo.readStreamProgress(key))!;
      if (confirm) {
        h.backend.emitState(f.video(next.uri, const Duration(seconds: 36)));
        expect((await pending).opened, isTrue);
        expect(player.multiSourcePlayback.activeWatchedMs, 34000);
      } else {
        h.backend.emitState(f.video(next.uri, const Duration(seconds: 55), tracks: []));
        player.cancelPendingStreamPlay();
        expect((await pending).opened, isFalse);
      }
      await player.closeCurrentMedia();
      final finalRow = (await h.repo.readStreamProgress(key))!;
      expect((saved.revision - periodic.revision, saved.positionMs, saved.watchedMs), (1, 35000, 34000));
      expect((finalRow.revision - saved.revision, finalRow.positionMs), confirm ? (1, 36000) : (0, 35000));
      expect(player.recentWatch.single.lastPosition.inMilliseconds, confirm ? 36000 : 35000);
    });
  }

  for (final mode in ['revision', 'source', 'episode']) {
    test('unverified $mode replacement cannot claim previous final progress', () async {
      final h = await f.start();
      addTearDown(h.close);
      final player = h.controller;
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, intent, position: (_) => const Duration(seconds: 1))).opened, isTrue);
      final original = player.multiSourcePlayback.activePartitionIdentity!;
      final oldGeneration = player.streamPlaybackSession.generation;
      final uri = h.backend.openRequests.single.uri;
      h.elapsedMs = 31000;
      h.backend.emitState(f.video(uri, const Duration(seconds: 32)));
      await player.multiSourcePlayback.drainPendingCommits();
      final prior = (await h.repo.readStreamProgress(original))!;
      h.elapsedMs = 34000;
      h.backend.emitState(f.video(uri, const Duration(seconds: 35)));
      final replacement = mode == 'episode'
          ? f.chapter(catalogId: 811, episodeNumber: 11, title: '第二季 第11集')
          : chapter;
      h.server.episodeName = replacement.displayTitle;
      if (mode == 'revision') {
        h.leases.evidenceBuilder = (grant) => StreamPlayAssetEvidence(
          strongEtag: '"etag-changed"',
          etagOrigin: grant.mediaUri.origin,
          etagResourcePath: grant.mediaUri.path,
          confirmedBindingRevision: 'binding-1',
        );
      }
      final rules = mode == 'source' ? [f.rule(name: 'Beta Rule', host: 'beta')] : intent.rules;
      final pending = player.openStreamPlay(f.intent(rules: rules, chapters: [replacement]));
      await f.wait(() => h.backend.openRequests.length == 2 && player.streamPlaybackSession.isOpen);
      final current = player.multiSourcePlayback.activePartitionIdentity!;
      final next = h.backend.openRequests.last;
      expect(current, isNot(original));
      expect(current.episode, replacement.episode);
      expect(next.startPosition, Duration.zero);
      await player.streamPlaybackSession.streamSessionBinding.onVerifiedOutput(oldGeneration);
      h.backend.emitState(f.video(next.uri, const Duration(seconds: 50), tracks: []));
      player.cancelPendingStreamPlay();
      expect((await pending).opened, isFalse);
      await player.closeCurrentMedia();
      final saved = (await h.repo.readStreamProgress(original))!;
      expect((saved.revision - prior.revision, saved.positionMs, saved.watchedMs), (1, 35000, 34000));
      expect(await h.repo.readStreamProgress(current), isNull);
      if (mode == 'episode') expect(await player.workspaceLibrary.lastOpened(current.episode), isNull);
      expect(player.recentWatch.every((row) => row.episodeKey == original.episode.episodeKey), isTrue);
    });
  }

  test('first failed open cannot create a library mark or a recent entry', () async {
    final h = await f.start();
    addTearDown(h.close);
    final player = h.controller;
    h.server.episodeName = chapter.displayTitle;
    final pending = player.openStreamPlay(intent);
    await f.wait(() => h.backend.openRequests.isNotEmpty && player.streamPlaybackSession.isOpen);
    final key = player.multiSourcePlayback.activePartitionIdentity!;
    await player.closeCurrentMedia();
    expect((await pending).opened, isFalse);
    expect(await player.workspaceLibrary.lastOpened(key.episode), isNull);
    expect(await h.repo.readStreamProgress(key), isNull);
    expect(player.recentWatch, isEmpty);
    expect(player.localQueueSnapshot().entries, isEmpty);
  });

  for (final mode in [
    'same partition', 'long rewind', 'manual seek', 'rewatch', 'past original',
    'failed seek', 'automatic seek', 'stale seek', 'replay', 'equal', 'cancel replacement',
    'replay without echo', 'early echo', 'no echo', 'stale first', 'stale then echo',
    'late stale', 'near without echo', 'opening', 'near stale',
    'pair rejected', 'pair no stale', 'pair accepted', 'pair unconfirmed', 'pair advance', 'pair retry',
    'pair same old target', 'pair overlap', 'pair repeated rejection',
    'order rejected', 'order accepted', 'order other rejected', 'order near rejected', 'order near accepted',
    'order paused rejected', 'order paused accepted', 'order buffering rejected', 'order buffering accepted',
    'order progress rejected', 'order progress accepted', 'order superseded', 'order latest',
    'order short advance rejected', 'order short advance accepted', 'order buffer then play',
  ]) {
    test('automatic rewind protects S02E10 through $mode', () async {
      final h = await f.start();
      addTearDown(h.close);
      final player = h.controller;
      h.server.episodeName = chapter.displayTitle;
      expect((await f.open(h, intent)).opened, isTrue);
      final key = player.multiSourcePlayback.activePartitionIdentity!;
      await player.closeCurrentMedia();
      final original = (await h.repo.readStreamProgress(key))!;
      final at = DateTime.utc(2026, 12, 17, 11, 50);
      expect(await h.repo.writeStreamProgress(
        identity: key,
        positionMs: 135000,
        durationMs: 1440000,
        watchedMs: 45000,
        completed: false,
        revision: 17,
        expectedRevision: original.revision,
        updatedAt: at,
      ), isTrue);
      if (mode == 'automatic seek') {
        h.backend.chaptersJson = '[{"title":"OP","time":0},{"title":"Story","time":120}]';
      }
      final long = mode != 'same partition' && mode != 'cancel replacement';
      await player.setPlaybackPreferences(PlaybackPreferences(resumeRewindSeconds: long ? 60 : 5));
      final rewatch = mode == 'rewatch';
      final open = rewatch ? f.intent(rules: intent.rules, chapters: [chapter], startPositionMs: 0) : intent;
      expect((await f.open(h, open, position: (start) => start + Duration(milliseconds: long ? 1 : 600))).opened, isTrue);
      final request = h.backend.openRequests.last;
      expect(request.startPosition.inMilliseconds, rewatch ? 0 : long ? 75000 : 130000);
      if (mode == 'cancel replacement') {
        final pending = player.openStreamPlay(intent);
        await f.wait(() => h.backend.openRequests.length == 3 && player.streamPlaybackSession.isOpen);
        player.cancelPendingStreamPlay();
        expect((await pending).opened, isFalse);
      } else if (!long) {
        expect((await f.open(h, intent)).opened, isTrue);
        expect(h.backend.openRequests.last.startPosition.inMilliseconds, 130600);
        expect(player.playbackState.position.inMilliseconds, 131200);
      } else {
        h.elapsedMs = 31000;
        h.backend.emitState(f.video(request.uri, Duration(seconds: rewatch ? 31 : 106)));
      }
      await player.multiSourcePlayback.drainPendingCommits();
      final mid = (await h.repo.readStreamProgress(key))!;
      final history = player.recentWatch.map((row) => row.lastPosition.inMilliseconds).toList();
      void emit(int seconds) => h.backend.emitState(f.video(request.uri, Duration(seconds: seconds)));
      int? beforeCloseMs;
      if (mode == 'opening') {
        final pending = player.openStreamPlay(intent);
        await f.wait(() => h.backend.openRequests.length == 3 && player.streamPlaybackSession.isOpen);
        await player.seekTo(const Duration(seconds: 115), exact: true);
        h.backend.emitState(f.video(h.backend.openRequests.last.uri, const Duration(seconds: 115)));
        expect((await pending).opened, isTrue);
      } else if (mode == 'replay without echo') {
        await player.replayCurrentMedia();
      } else if (mode.startsWith('near ')) {
        await player.seekTo(const Duration(milliseconds: 106300), exact: true);
        if (mode == 'near stale') emit(106);
      } else if (['manual seek', 'early echo', 'no echo', 'stale first', 'stale then echo', 'late stale'].contains(mode)) {
        final seek = player.seekTo(const Duration(seconds: 115), exact: true);
        if (mode == 'early echo') emit(115);
        await seek;
        if (mode == 'stale first' || mode == 'stale then echo') emit(106);
        if (mode == 'manual seek' || mode == 'stale then echo' || mode == 'late stale') emit(115);
        if (mode == 'late stale') emit(106);
      } else if (mode.startsWith('order ')) {
        await player.seekTo(const Duration(seconds: 115), exact: true);
        emit(115);
        expect(player.playbackState.position.inMilliseconds, 115000);
        final rejected = mode.endsWith('rejected');
        final near = mode.startsWith('order near');
        final status = mode.startsWith('order buffer')
            ? PlaybackStatus.buffering
            : mode.startsWith('order paused') ? PlaybackStatus.paused : PlaybackStatus.playing;
        final error = StateError('second seek rejected');
        if (rejected) h.backend.seekFailure = error;
        final targetMs = mode == 'order other rejected' ? 120000 : near ? 106300 : 106000;
        final seek = player.seekTo(Duration(milliseconds: targetMs), exact: true);
        final settled = rejected ? expectLater(seek, throwsA(same(error))) : seek;
        final sample = Duration(milliseconds: near ? 106200 : 106000);
        h.backend.emitState(f.video(request.uri, sample).copyWith(status: status));
        final early = player.playbackState;
        if (mode.startsWith('order progress')) emit(116);
        if (mode.startsWith('order short advance')) {
          h.backend.emitState(f.video(request.uri, const Duration(milliseconds: 115200)));
        }
        if (mode == 'order buffer then play') emit(106);
        if (mode == 'order latest') {
          h.backend.emitState(f.video(request.uri, const Duration(milliseconds: 106400)));
        }
        if (mode == 'order superseded') {
          final next = player.seekTo(const Duration(seconds: 124), exact: true);
          emit(124);
          await next;
        }
        await settled;
        h.backend.seekFailure = null;
        expect((early.status, early.position.inMilliseconds), (status, 115000));
        expect(player.playbackState.status, mode == 'order buffer then play' ? PlaybackStatus.playing : status);
        if (status == PlaybackStatus.paused) {
          await player.multiSourcePlayback.drainPendingCommits();
          final paused = (await h.repo.readStreamProgress(key))!;
          expect((paused.positionMs, paused.revision), (115000, 18));
        }
        beforeCloseMs = player.playbackState.position.inMilliseconds;
      } else if (mode.startsWith('pair ')) {
        final first = player.seekTo(const Duration(seconds: 115), exact: true);
        if (mode != 'pair overlap') await first;
        if (mode != 'pair unconfirmed' && mode != 'pair overlap') {
          emit(115);
          expect(player.playbackState.position.inMilliseconds, 115000);
        }
        if (mode == 'pair accepted') {
          await player.seekTo(const Duration(seconds: 120), exact: true);
          emit(120);
        } else {
          final error = StateError('second seek rejected');
          h.backend.seekFailure = error;
          final second = Duration(seconds: mode == 'pair same old target' ? 106 : 120);
          await expectLater(player.seekTo(second, exact: true), throwsA(same(error)));
          if (mode == 'pair repeated rejection') {
            await expectLater(player.seekTo(const Duration(seconds: 122), exact: true), throwsA(same(error)));
          }
          h.backend.seekFailure = null;
        }
        if (mode == 'pair overlap') await first;
        if (mode == 'pair unconfirmed' || mode == 'pair overlap') emit(115);
        if (mode != 'pair no stale') emit(106);
        if (mode == 'pair advance') emit(116);
        if (mode == 'pair retry') {
          await player.seekBy(const Duration(seconds: 8));
          expect(h.backend.currentState.position.inSeconds, 123);
          emit(123);
        }
        beforeCloseMs = player.playbackState.position.inMilliseconds;
      } else if (mode == 'failed seek') {
        h.backend.seekFailure = StateError('rejected');
        await expectLater(player.seekTo(const Duration(seconds: 115)), throwsStateError);
        h.backend.emitState(f.video(request.uri, const Duration(seconds: 107)));
      } else if (mode == 'automatic seek') {
        await player.setAutoSkipOpEd(true);
        await f.wait(() => h.backend.currentState.position.inSeconds == 120);
        h.backend.emitState(f.video(request.uri, const Duration(seconds: 120)));
      } else if (mode == 'stale seek') {
        player.playbackQueueCoordinator.confirmUserSeek(player.streamPlaybackSession.generation - 1);
        player.multiSourcePlayback.prepareUserSeek(player.streamPlaybackSession.generation - 1)?.call();
        emit(115);
      } else if (mode == 'replay') {
        await player.replayCurrentMedia();
        h.backend.emitState(f.video(request.uri, const Duration(seconds: 3)));
      } else if (mode == 'equal') {
        h.elapsedMs = 60000;
        h.backend.emitState(f.video(request.uri, const Duration(seconds: 135)));
      } else if (mode == 'past original') {
        h.elapsedMs = 65000;
        h.backend.emitState(f.video(request.uri, const Duration(seconds: 140)));
      }
      await player.closeCurrentMedia();
      final end = (await h.repo.readStreamProgress(key))!;
      final expected = switch (mode) {
        'manual seek' || 'early echo' || 'stale then echo' || 'late stale' => 115000,
        'pair rejected' || 'pair no stale' => 115000,
        'pair same old target' || 'pair repeated rejection' => 115000,
        'pair accepted' => 120000,
        'pair advance' => 116000,
        'pair retry' => 123000,
        'order accepted' || 'order paused accepted' => 106000,
        'order near accepted' => 106200,
        'order progress rejected' || 'order progress accepted' => 116000,
        'order superseded' => 124000,
        'order latest' => 106400,
        'order short advance rejected' || 'order short advance accepted' => 115200,
        'order buffer then play' => 106000,
        'order rejected' || 'order other rejected' || 'order near rejected' || 'order paused rejected' ||
        'order buffering rejected' || 'order buffering accepted' => 115000,
        'rewatch' => 31000,
        'replay' => 3000,
        'past original' => 140000,
        _ => 135000,
      };
      final terminalRevision = mode.startsWith('order paused') ? 19 : 18;
      if (mode.startsWith('order ') || (mode.startsWith('pair ') && expected != 135000)) {
        final resume = await h.repo.readStreamContinueProgress(key.episode, originalSource: key.sourceKey);
        final recent = player.recentWatch.single.lastPosition.inMilliseconds;
        expect((beforeCloseMs, end.positionMs, end.revision, recent, resume?.positionMs),
            (expected, expected, terminalRevision, expected, expected));
        expect((await f.open(h, intent)).opened, isTrue);
        expect(h.backend.openRequests.last.startPosition.inMilliseconds, expected);
        await player.closeCurrentMedia();
      }
      expect((mid.positionMs, end.positionMs), (rewatch ? 31000 : 135000, expected));
      if (!rewatch) {
        expect((mid.revision, mid.watchedMs, mid.updatedAt), (17, 45000, at));
        expect(history, isEmpty);
      }
      if (expected == 115000) {
        expect((end.revision, player.recentWatch.single.lastPosition.inMilliseconds), (terminalRevision, expected));
      }
      if (expected == 135000) {
        final row = LibraryEpisodeRecord(seriesCanonicalId: key.episode.resolvedSeriesId,
            episodeKey: key.episode.episodeKey, title: chapter.displayTitle, updatedAt: at);
        expect(player.workspaceLibrary.resumeEpisode(row).lastPositionMs, expected);
        expect((end.revision, end.watchedMs, end.updatedAt), (17, 45000, at));
        expect(player.recentWatch, isEmpty);
      }
    });
  }
}
