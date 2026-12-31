import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart' show VelaToastKind;

import '../../control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine, kTestRuntimeConfig;
import '../../m2_multisource_playback_w4_test.dart'
    show MultiSourceTestBackend;
import '../../stream_session_binding_test.dart'
    show streamFixtures;

class _Gate extends ControlCenterFakePlayerBackend {
  final inner = MultiSourceTestBackend()
    ..chaptersJson = '[{"title":"OP","time":0},{"title":"Story","time":120}]';
  final release = Completer<void>();
  final failure = StateError('controlled seek rejection');
  final calls = <(int, bool)>[];
  bool reject = true;
  final manual = Completer<void>();
  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    calls.add((position.inMilliseconds, exact));
    if (calls.length > 1) return manual.future;
    await release.future;
    if (reject) throw failure;
  }
  @override
  Future<String?> getEngineProperty(String name) => inner.getEngineProperty(name);
  @override
  PlaybackState get currentState => inner.currentState;
  @override
  Stream<PlaybackState> get stateStream => inner.stateStream;
  @override
  Future<void> open(MediaOpenRequest request) => inner.open(request);
  @override
  Future<void> stop() => inner.stop();
  @override
  Future<void> dispose() async {
    await inner.dispose();
    await super.dispose();
  }
}

class _Sink extends Fake implements RemoteMediaSourceAdapter, PlaybackReporter {
  _Sink(this.repo, this.endpoint);
  final SqliteLibraryRepository repo;
  @override
  final MediaSourceEndpoint endpoint;
  final seen = <(PlaybackReportEvent, int, int, int)>[];
  @override
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload) async {
    final rows = await repo.readCatalogSnapshot((v) => v.pendingPlaybackReports());
    final matches = rows.where((r) => r.reportKey == payload.reportKey && r.revision == payload.revision).length;
    seen.add((payload.event, payload.revision, payload.positionMs, matches));
    return ConnectionReport(status: ConnectionStatus.ok);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = streamFixtures;
  final now = DateTime.utc(2026, 12, 17, 12);
  for (final (name, expected) in [
    ('auto stale success', 146000), ('auto stale error', 146000),
    ('auto pending success', 146000), ('auto pending error', 146000),
    ('baseline', 106200), ('auto empty', 106000), ('auto reject', 106000),
    ('manual reject', 106000), ('auto success', 120000), ('auto natural', 120000),
    ('auto advance', 106200), ('auto eligible', 106000), ('manual eligible', 106000),
  ]) {
    test('chapter seek confirmation: $name', () async {
      final auto = name.startsWith('auto');
      final replaced = expected == 146000;
      final pending = name.startsWith('auto pending');
      final long = name.endsWith('eligible') || replaced;
      final natural = name == 'auto natural';
      final start = natural ? 119800 : 106000;
      final gate = _Gate()..reject = !name.endsWith('success');
      final b = gate.inner;
      final client = MockClient((_) async => fail('Unexpected metadata request'));
      addTearDown(client.close);
      final offline = HttpBangumiSearchClient(client: client);
      final h = await f.start(bangumiSearchClient: offline);
      addTearDown(h.close);
      final root = await h.root.createTemp('autoearly-');
      final dir = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
      final repo = await SqliteLibraryRepository.open(dir);
      addTearDown(repo.close);
      addTearDown(gate.dispose);
      final chapter = f.chapter(catalogId: 810, episodeNumber: 10, title: '\u7b2c\u4e8c\u5b63 \u7b2c10\u96c6');
      h.server.episodeName = chapter.displayTitle;
      final rule = f.rule(name: 'Alpha Rule', host: 'alpha');
      final intent = f.intent(rules: [rule], chapters: [chapter]);
      final sink = _Sink(repo, MediaSourceEndpoint(
        endpointId: 'stream-rule:${rule.document.id}', kind: MediaSourceKind.communityExtension,
        displayName: 'Counter', baseUri: Uri.parse('https://counter.invalid'),
      ));
      await repo.catalogTransaction((tx) async {
        await tx.putEndpoint(sink.endpoint);
        await tx.putSeries(LibrarySeriesRecord(canonicalId: chapter.episode.resolvedSeriesId,
            displayTitle: 'Target Work', createdAt: now, updatedAt: now));
      });
      var elapsed = 0;
      final player = VelaPlayerController(
        playerBackend: gate, runtimeConfig: kTestRuntimeConfig,
        qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false), bangumiSearchClient: offline,
        settingsStore: AppSettingsStore(persistToDisk: false), catalogRepository: repo,
        credentialStore: MemoryCredentialStore(), dataDir: dir, watchElapsedMs: () => elapsed,
        nowUtc: () => now, streamClock: () => now, streamHttpClient: h.server, streamLeaseFactory: h.leases.open,
        remoteAdapterFactory: (ep, _) => ep.endpointId == sink.endpoint.endpointId ? sink : null,
      );
      addTearDown(() async {
        if (!gate.manual.isCompleted) gate.manual.complete();
        if (!gate.release.isCompleted) gate.release.complete();
        player.dispose();
        await pumpEventQueue();
      });
      await player.initialize();
      final playback = player.multiSourcePlayback;
      int live() => player.playbackState.position.inMilliseconds;
      void emit(int ms) => b.emitState(f.video(b.openRequests.last.uri, Duration(milliseconds: ms)));
      Future<int> open(int? position) async {
        final index = b.openRequests.length;
        final pending = player.openStreamPlay(intent);
        await f.wait(() => b.openRequests.length > index);
        final actual = b.openRequests.last.startPosition.inMilliseconds;
        emit(position ?? actual + 600);
        expect((await pending).opened, isTrue);
        return actual;
      }
      Future<void> drain() async {
        await playback.drainPendingCommits();
        await player.workspaceLibrary.flushPendingReports();
      }
      expect(await open(long ? 75000 : start), 0);
      final key = playback.activePartitionIdentity!;
      final generation = player.streamPlaybackSession.generation;
      expect((key.episode, key.sourceKey.endpointId), (chapter.episode, sink.endpoint.endpointId));
      await playback.drainPendingCommits();
      expect(await repo.readStreamProgress(key), isNull);
      if (long) { elapsed = 31000; emit(start); }
      await drain();
      final before = await repo.readStreamProgress(key);
      expect((live(), gate.calls.length, before?.revision), (start, 0, long ? 1 : null));
      var provisional = live();
      if (name != 'baseline') {
        Future<void>? outcome;
        final oldToast = player.activeToast?.id;
        if (auto) {
          await f.wait(() => player.chaptersListenable.value.isNotEmpty);
          await player.setAutoSkipOpEd(true);
        } else {
          outcome = expectLater(player.seekTo(const Duration(seconds: 120), exact: true), throwsA(same(gate.failure)));
        }
        await f.wait(() => gate.calls.isNotEmpty);
        expect(gate.calls, [(120000, true)]);
        if (natural) elapsed += 200;
        if (name != 'auto empty') emit(120000);
        provisional = live();
        if (replaced) {
          final notices = <VelaToastKind>[];
          void onToast() {
            final toast = player.activeToast;
            if (toast != null) notices.add(toast.kind);
          }
          player.toastListenable.addListener(onToast);
          final manual = player.seekTo(const Duration(seconds: 146), exact: true);
          await f.wait(() => gate.calls.length == 2);
          expect(gate.calls.last, (146000, true));
          if (!pending) {
            gate.manual.complete();
            await manual;
          }
          emit(146000);
          gate.release.complete();
          await player.streamPlaybackSession.enqueue(() async {});
          await pumpEventQueue();
          expect(live(), pending ? start : expected);
          if (pending) {
            gate.manual.complete();
            await manual;
          }
          await pumpEventQueue();
          player.toastListenable.removeListener(onToast);
          expect(notices, isEmpty);
          await player.setAutoSkipOpEd(false);
        } else {
          gate.release.complete();
        }
        if (auto && !replaced) {
          await f.wait(() => player.activeToast?.id != oldToast &&
              player.activeToast?.kind == (gate.reject ? VelaToastKind.error : VelaToastKind.success));
          await player.setAutoSkipOpEd(false);
        } else if (!auto) {
          await outcome!;
        }
      }
      final settled = live();
      if (name == 'baseline' || name == 'auto advance') { elapsed += 200; emit(106200); }
      await drain();
      final mid = await repo.readStreamProgress(key);
      final atClose = live();
      expect((player.streamPlaybackSession.generation, playback.activePartitionIdentity), (generation, key));
      await player.closeCurrentMedia();
      await drain();
      final row = await repo.readStreamProgress(key);
      final resume = await repo.readStreamContinueProgress(key.episode, originalSource: key.sourceKey);
      final recent = player.recentWatch.map((e) => e.lastPosition.inMilliseconds).toList();
      final box = await repo.readCatalogSnapshot((v) => v.pendingPlaybackReports());
      final catalog = await repo.readCatalogSnapshot((v) => v.episodes(chapter.episode.resolvedSeriesId));
      final stored = catalog.where((e) => e.episodeKey == chapter.episode.episodeKey).firstOrNull;
      final reports = sink.seen.toList();
      final reopen = await open(null);
      await player.closeCurrentMedia();
      final tuple = (atClose, row?.positionMs, resume?.positionMs, reopen);
      final rev = (before?.revision, mid?.revision, row?.revision);
      final lib = (stored?.revision, stored?.lastPositionMs);
      expect(rev, long ? (1, 1, 2) : (null, null, 1));
      expect(box, isEmpty);
      expect(row?.completed, isFalse);
      expect(reports.length, long ? 2 : 0);
      expect(gate.calls.length, replaced ? 2 : name == 'baseline' ? 0 : 1);
      expect(tuple, (expected, expected, expected, expected));
      expect(recent, long ? [expected] : isEmpty);
      expect(lib, long ? (2, expected) : (null, null));
      if (long) {
        expect(reports, [(PlaybackReportEvent.playing, 1, 106000, 1),
          (PlaybackReportEvent.stopped, 2, expected, 1)]);
      }
      expect(provisional, natural ? 120000 : start);
      if (name != 'auto advance' && name != 'baseline') expect(settled, expected);
    });
  }
}