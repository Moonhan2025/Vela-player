import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/playback_evidence.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _Reporter implements RemoteMediaSourceAdapter, PlaybackReporter {
  @override
  final endpoint = MediaSourceEndpoint(
    endpointId: 'nas',
    kind: MediaSourceKind.privateCloud,
    protocol: MediaSourceProtocol.emby,
    displayName: 'NAS',
    baseUri: Uri.parse('https://nas.example.test'),
    credentialRef: 'test',
  );
  final reports = <PlaybackReportPayload>[];
  @override
  Future<MediaOpenRequest> resolveSource(SourceItemRef ref) async =>
      MediaOpenRequest(uri: ref.locator!);
  @override
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload) async {
    reports.add(payload);
    return ConnectionReport(status: ConnectionStatus.ok);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'replay EOF guard preserves short, unknown and explicitly sought ends',
    () {
      const session = (
        generation: 1,
        openingGeneration: 1,
        uri: 'last.mkv',
        open: true,
      );
      for (final seconds in [0, 8, 1440]) {
        final evidence = PlaybackEvidence();
        final playing = PlaybackState(
          currentUri: session.uri,
          status: PlaybackStatus.playing,
          duration: Duration(seconds: seconds),
        );
        evidence.observe(
          session,
          playing,
          matches: true,
          telemetry: const PlaybackTelemetry(),
        );
        final end = playing.copyWith(
          status: PlaybackStatus.completed,
          position: Duration(seconds: seconds == 0 ? 1440 : seconds),
        );
        expect(evidence.isStaleReplayEnd(end), seconds == 1440);
        evidence.seek(end.position);
        expect(evidence.isStaleReplayEnd(end), isFalse);
      }
    },
  );
  for (final (stale, finish) in [(false, false), (true, false), (true, true)]) {
    test(
      'last episode replay saves its own watch, stale EOF = $stale, finish = $finish',
      () async {
        final dir = await Directory.systemTemp.createTemp('vela-replay-');
        addTearDown(() => dir.delete(recursive: true));
        final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
        final repo = await SqliteLibraryRepository.open(data);
        addTearDown(repo.close);
        final remote = _Reporter();
        final now = DateTime.utc(2026);
        final source = SourceItemRef(
          endpointId: 'nas',
          providerItemId: 'last',
          kind: MediaSourceKind.privateCloud,
          locator: 'https://nas.example.test/last.mkv',
          seriesCanonicalId: 'series',
          episodeKey: 's1e1',
        );
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(remote.endpoint);
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: 'series',
              displayTitle: 'Series',
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: 'nas',
              scanSessionId: 'scan',
              items: [
                (
                  item: source,
                  facts: SourceItemFacts(
                    sourceKey: source.key,
                    availability: SourceItemAvailability.available,
                    directPlay: true,
                  ),
                  metadata: EpisodeMetadataPatch(
                    seriesCanonicalId: 'series',
                    episodeKey: 's1e1',
                    title: 'Last',
                    seasonNumber: 1,
                    episodeNumber: 1,
                    durationMs: 1440000,
                  ),
                ),
              ],
            ),
          );
        });
        final backend = MultiSourceTestBackend();
        var elapsed = 0;
        final player = VelaPlayerController(
          playerBackend: backend,
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: AppSettingsStore(persistToDisk: false),
          catalogRepository: repo,
          credentialStore: MemoryCredentialStore(),
          dataDir: data,
          streamIdentityResolver: stale
              ? (episode, item, _) => StreamIdentity(
                  episode: episode,
                  sourceKey: item.key,
                  assetRevision: 'asset-v1',
                  bindingRevision: 'binding-v1',
                )
              : null,
          remoteAdapterFactory: (ep, _) => remote,
          watchElapsedMs: () => elapsed,
          nowUtc: () => now.add(Duration(milliseconds: elapsed)),
        );
        addTearDown(player.dispose);
        await player.initialize();
        final session = player.multiSourcePlayback;
        Future<void> drain() async {
          await session.drainPendingCommits();
          await player.workspaceLibrary.flushPendingReports();
        }

        void sample(
          int seconds, [
          PlaybackStatus status = PlaybackStatus.playing,
        ]) {
          elapsed += 5000;
          backend.emitState(
            backend.currentState.copyWith(
              position: Duration(seconds: seconds),
              tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
              status: status,
            ),
          );
        }

        final opened = await player.openLogicalEpisode(
          LogicalEpisodeKey('series', 's1e1'),
          showToast: false,
        );
        expect(opened.succeeded, isTrue);
        final first = session.watchGeneration;
        final partition = session.activePartitionIdentity;
        if (stale) expect(partition, isNotNull);
        for (var t = 5; t <= 30; t += 5) {
          sample(t);
          await drain();
        }
        expect(session.activeWatchedMs, 30000);
        await player.seekTo(const Duration(seconds: 1435));
        expect(session.watchGeneration, first);
        sample(1435);
        expect(
          session.activeWatchedMs,
          30000,
          reason: 'ordinary seek preserves watch',
        );
        sample(1440, PlaybackStatus.completed);
        await drain();
        expect(remote.reports.map((r) => r.event), [
          PlaybackReportEvent.playing,
          PlaybackReportEvent.stopped,
        ]);
        expect(remote.reports.last.played, isTrue);
        if (partition != null) {
          expect((await repo.readStreamProgress(partition))?.completed, isTrue);
        }
        await player.replayCurrentMedia();
        expect(session.watchGeneration, first + 1);
        expect(session.activeWatchedMs, 0);
        expect(backend.openRequests, hasLength(1));
        if (stale) {
          sample(1440, PlaybackStatus.completed);
          expect(player.playbackState.position, Duration.zero);
          expect(player.playbackState.status, isNot(PlaybackStatus.completed));
          sample(0, PlaybackStatus.completed);
          expect(player.playbackState.status, isNot(PlaybackStatus.completed));
        }
        sample(0);
        for (var t = 5; t <= 40; t += 5) {
          sample(t);
          if (stale && t == 5) {
            backend.emitState(
              backend.currentState.copyWith(
                status: PlaybackStatus.completed,
                position: const Duration(minutes: 24),
              ),
            );
            expect(player.playbackState.status, PlaybackStatus.playing);
            expect(player.playbackState.position, const Duration(seconds: 5));
          }
          await drain();
        }
        if (finish) {
          await player.seekTo(const Duration(seconds: 1435));
          sample(1435);
          sample(1440, PlaybackStatus.completed);
          await drain();
          expect(player.playbackState.status, PlaybackStatus.completed);
          expect(remote.reports.last.played, isTrue);
        }
        await player.closeCurrentMedia();
        await drain();
        expect(remote.reports.skip(2).map((r) => r.event), [
          PlaybackReportEvent.playing,
          PlaybackReportEvent.progress,
          PlaybackReportEvent.stopped,
        ]);
        expect(remote.reports.last.played, finish);
        final row = await repo.readCatalogSnapshot(
          (view) async => (await view.episodes('series')).single,
        );
        expect(row.lastPositionMs, finish ? 1440000 : 40000);
        expect(row.watchedMs, finish ? 45000 : 40000);
        expect(row.completed, finish);
        if (partition != null) {
          final saved = await repo.readStreamProgress(partition);
          expect(saved?.positionMs, row.lastPositionMs);
          expect(saved?.watchedMs, row.watchedMs);
          expect(saved?.completed, finish);
        }
      },
    );
  }
}
