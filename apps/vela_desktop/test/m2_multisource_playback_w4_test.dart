import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/subtitles/secure_external_subtitle_loader.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_media_source_adapter.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

VelaDataDir _tempDataDir(Directory tempDir) =>
    VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': tempDir.path});

final class _FakePlaybackClock {
  int nowMs = 0;

  void advance(int deltaMs) {
    nowMs += deltaMs;
  }

  int call() => nowMs;
}

final class MultiSourceTestBackend extends ControlCenterFakePlayerBackend {
  final StreamController<PlaybackState> states =
      StreamController<PlaybackState>.broadcast(sync: true);
  final List<MediaOpenRequest> openRequests = <MediaOpenRequest>[];
  Object? seekFailure;
  final Map<String, Object> failOpenByUri = <String, Object>{};
  PlaybackState _liveState = const PlaybackState(status: PlaybackStatus.idle);
  Duration defaultDuration = const Duration(minutes: 24);
  String chaptersJson = '';

  @override
  Future<String?> getEngineProperty(String name) async =>
      name == 'chapter-list' ? chaptersJson : super.getEngineProperty(name);

  @override
  PlaybackState get currentState => _liveState;

  @override
  Stream<PlaybackState> get stateStream => states.stream;

  void emitState(PlaybackState state) {
    _liveState = state;
    states.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openRequests.add(request);
    final error = failOpenByUri[request.uri];
    if (error != null) {
      throw error;
    }
    _liveState = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      position: request.startPosition,
      duration: defaultDuration,
    );
    states.add(_liveState);
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    if (seekFailure case final error?) throw error;
    _liveState = _liveState.copyWith(position: position);
  }

  @override
  Future<void> stop() async {
    _liveState = const PlaybackState(status: PlaybackStatus.idle);
    states.add(_liveState);
  }

  @override
  Future<void> dispose() async {
    await states.close();
    await super.dispose();
  }
}

final class _FakeRemoteAdapter
    implements RemoteMediaSourceAdapter, PlaybackReporter {
  _FakeRemoteAdapter({
    required this.endpoint,
    required this.resolveHandler,
  });

  @override
  final MediaSourceEndpoint endpoint;

  @override
  String get providerId => endpoint.endpointId;

  @override
  String get displayName => endpoint.displayName;

  @override
  MediaSourceKind get kind => endpoint.kind;

  @override
  bool get supportsSearch => false;

  final Future<MediaOpenRequest> Function(SourceItemRef ref) resolveHandler;
  ConnectionStatus reportStatus = ConnectionStatus.ok;
  final List<PlaybackReportPayload> receivedReports = <PlaybackReportPayload>[];
  void Function(PlaybackReportPayload payload)? onReport;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<T> withEndpointCredential<T>(
    FutureOr<T> Function(Uint8List? secret) action,
  ) async => await action(null);

  @override
  Future<ConnectionReport> testConnectionReport() async =>
      ConnectionReport(status: reportStatus);

  @override
  Future<bool> testConnection() async => reportStatus == ConnectionStatus.ok;

  @override
  Future<MediaOpenRequest> resolveSource(SourceItemRef ref) =>
      resolveHandler(ref);

  @override
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload) async {
    receivedReports.add(payload);
    onReport?.call(payload);
    return ConnectionReport(status: reportStatus);
  }
}

Future<void> _seedSeries(
  SqliteLibraryRepository repo, {
  required String seriesId,
  required String title,
  required DateTime now,
}) async {
  await repo.catalogTransaction((tx) async {
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: seriesId,
        displayTitle: title,
        createdAt: now,
        updatedAt: now,
      ),
    );
  });
}

Future<void> _seedEndpoint(
  SqliteLibraryRepository repo,
  MediaSourceEndpoint endpoint,
) async {
  await repo.catalogTransaction((tx) async {
    await tx.putEndpoint(endpoint);
  });
}

Future<void> _seedScanItem(
  SqliteLibraryRepository repo, {
  required String endpointId,
  required String scanSessionId,
  required SourceItemRef item,
  required SourceItemFacts facts,
  required EpisodeMetadataPatch metadata,
}) async {
  await repo.catalogTransaction((tx) async {
    await tx.applyScanBatch(
      LibraryScanBatch(
        endpointId: endpointId,
        scanSessionId: scanSessionId,
        items: <LibraryScanItem>[(item: item, facts: facts, metadata: metadata)],
      ),
    );
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('W4 G6 Multi-source playback, 1A watch gate, subtitles & security', () {
    test(
      '1A watch gate misclick (10s + seek to 80% + close) leaves SQLite progress, catalog order, legacy history, and remote Sessions untouched',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_1a_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 1, 10, 0);
        final t1 = DateTime.utc(2026, 4, 1, 11, 0);
        final t2 = DateTime.utc(2026, 4, 1, 12, 0);

        final embyEndpoint = MediaSourceEndpoint(
          endpointId: 'emby-1',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.emby,
          displayName: 'Emby NAS',
          baseUri: Uri.parse('https://nas.example.test'),
          credentialRef: 'cred-emby-1',
        );
        await _seedEndpoint(repo, embyEndpoint);
        await _seedSeries(repo, seriesId: 'series-a', title: 'Series A', now: t0);
        await _seedSeries(repo, seriesId: 'series-b', title: 'Series B', now: t0);

        final sAEp1 = SourceItemRef(
          endpointId: 'emby-1',
          providerItemId: 'item-a1',
          kind: MediaSourceKind.privateCloud,
          locator: 'https://nas.example.test/items/item-a1',
          seriesCanonicalId: 'series-a',
          episodeKey: 's1e1',
        );
        final sAEp2 = SourceItemRef(
          endpointId: 'emby-1',
          providerItemId: 'item-a2',
          kind: MediaSourceKind.privateCloud,
          locator: 'https://nas.example.test/items/item-a2',
          seriesCanonicalId: 'series-a',
          episodeKey: 's1e2',
        );
        final sBEp1 = SourceItemRef(
          endpointId: 'emby-1',
          providerItemId: 'item-b1',
          kind: MediaSourceKind.privateCloud,
          locator: 'https://nas.example.test/items/item-b1',
          seriesCanonicalId: 'series-b',
          episodeKey: 's1e1',
        );

        await _seedScanItem(
          repo,
          endpointId: 'emby-1',
          scanSessionId: 'scan-1',
          item: sAEp1,
          facts: SourceItemFacts(
            sourceKey: sAEp1.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 'series-a',
            episodeKey: 's1e1',
            title: 'Series A EP01',
            seasonNumber: 1,
            episodeNumber: 1,
            durationMs: 1440000,
          ),
        );
        await _seedScanItem(
          repo,
          endpointId: 'emby-1',
          scanSessionId: 'scan-1',
          item: sAEp2,
          facts: SourceItemFacts(
            sourceKey: sAEp2.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 'series-a',
            episodeKey: 's1e2',
            title: 'Series A EP02',
            seasonNumber: 1,
            episodeNumber: 2,
            durationMs: 1440000,
          ),
        );
        await _seedScanItem(
          repo,
          endpointId: 'emby-1',
          scanSessionId: 'scan-1',
          item: sBEp1,
          facts: SourceItemFacts(
            sourceKey: sBEp1.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 'series-b',
            episodeKey: 's1e1',
            title: 'Series B EP01',
            seasonNumber: 1,
            episodeNumber: 1,
            durationMs: 1440000,
          ),
        );

        // Seed existing admitted progress: Series B watched MORE recently than Series A.
        await repo.catalogTransaction((tx) async {
          await tx.commitProgress(
            ProgressCommit(
              episode: LogicalEpisodeKey('series-a', 's1e1'),
              positionMs: 120000,
              durationMs: 1440000,
              watchedMs: 120000,
              revision: 1,
              updatedAt: t1,
            ),
          );
          await tx.commitProgress(
            ProgressCommit(
              episode: LogicalEpisodeKey('series-b', 's1e1'),
              positionMs: 60000,
              durationMs: 1440000,
              watchedMs: 60000,
              revision: 1,
              updatedAt: t2,
            ),
          );
        });

        final fakeAdapter = _FakeRemoteAdapter(
          endpoint: embyEndpoint,
          resolveHandler: (ref) async => MediaOpenRequest(
            uri: 'https://nas.example.test/Videos/${ref.providerItemId}/stream',
          ),
        );
        final backend = MultiSourceTestBackend();
        final clock = _FakePlaybackClock();
        final history = LocalWatchHistoryStore(persistToDisk: false);
        final controller = VelaPlayerController(
          playerBackend: backend,
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: history,
          settingsStore: AppSettingsStore(persistToDisk: false),
          catalogRepository: repo,
          credentialStore: MemoryCredentialStore(),
          dataDir: dataDir,
          remoteAdapterFactory: (ep, _) =>
              ep.endpointId == 'emby-1' ? fakeAdapter : null,
          watchElapsedMs: clock.call,
          nowUtc: () => DateTime.utc(2026, 4, 1, 13, 0),
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        // Open Series A EP02 (older series), watch only 10s (< 30s and < 2%),
        // seek to 80% (1152s), pause, and close.
        final res = await controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e2'),
          showToast: false,
        );
        expect(res.succeeded, isTrue);

        const uri = 'https://nas.example.test/Videos/item-a2/stream';
        clock.advance(5000);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uri,
            tracks: [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
            position: Duration(seconds: 5),
            duration: Duration(minutes: 24),
          ),
        );
        clock.advance(5000);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uri,
            tracks: [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
            position: Duration(seconds: 10),
            duration: Duration(minutes: 24),
          ),
        );
        await pumpEventQueue();
        expect(await controller.workspaceLibrary.lastOpened(LogicalEpisodeKey('series-a','s1e2')), isNotNull);
        expect(controller.workspaceLibrary.activityListenable.value?.committed, isFalse);
        expect(controller.multiSourcePlayback.activeWatchedMs, 10000);
        expect(controller.multiSourcePlayback.isCurrentWatchEligible, isFalse);

        // Seek to 80% — must set discontinuity and NEVER count toward watchedMs.
        await controller.seekTo(const Duration(seconds: 1152));
        clock.advance(500);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uri,
            position: Duration(seconds: 1152),
            duration: Duration(minutes: 24),
          ),
        );
        clock.advance(500);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.paused,
            currentUri: uri,
            position: Duration(seconds: 1152),
            duration: Duration(minutes: 24),
          ),
        );
        await controller.closeCurrentMedia();
        await pumpEventQueue();

        // Verify zero SQLite mutation on s1e2, catalog order intact,
        // zero legacy history writes, and zero remote Sessions calls.
        final snapshot = await repo.readCatalogSnapshot((view) async {
          final order = await view.querySeries(
            LibrarySeriesQuery(order: LibrarySeriesOrder.lastWatched),
          );
          final ep2 = (await view.episodes('series-a'))
              .firstWhere((e) => e.episodeKey == 's1e2');
          final ep1 = (await view.episodes('series-a'))
              .firstWhere((e) => e.episodeKey == 's1e1');
          final outbox = await view.pendingPlaybackReports();
          return (order: order.items, ep2: ep2, ep1: ep1, outbox: outbox);
        });

        expect(
          snapshot.order.map((s) => s.canonicalId).toList(),
          equals(<String>['series-b', 'series-a']),
        );
        expect(snapshot.ep2.lastPositionMs, 0);
        expect(snapshot.ep2.watchedMs, isNull);
        expect(snapshot.ep2.lastWatchedAt, isNull);
        expect(snapshot.ep2.revision, 0);
        expect(snapshot.ep1.lastPositionMs, 120000);
        expect(snapshot.outbox, isEmpty);
        expect(fakeAdapter.receivedReports, isEmpty);
        expect(history.entries, isEmpty);
        final next = await controller.workspaceLibrary.resolveSeriesAction('series-a');
        expect(next.episode?.episodeKey, 's1e2');
        expect(next.startPositionMs, 1152000);
        await controller.openLogicalEpisode(LogicalEpisodeKey('series-a', 's1e2'), showToast: false);
        expect(backend.openRequests.last.startPosition, const Duration(seconds: 1152));
        await controller.closeCurrentMedia();
      },
    );

    test(
      'Source selection priority (local-first), 401/302 failover, cross-source watchedMs retention, Sessions lifecycle, offline outbox & stale ACK protection',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_failover_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 2, 10, 0);
        final epDisabled = MediaSourceEndpoint(
          endpointId: 'ep-disabled',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.emby,
          displayName: 'Disabled',
          baseUri: Uri.parse('https://disabled.example.test'),
          enabled: false,
        );
        final epRemoteA = MediaSourceEndpoint(
          endpointId: 'ep-a',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.emby,
          displayName: 'Remote A (401)',
          baseUri: Uri.parse('https://a.example.test'),
        );
        final epRemoteB = MediaSourceEndpoint(
          endpointId: 'ep-b',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.jellyfin,
          displayName: 'Remote B (302 cross-origin)',
          baseUri: Uri.parse('https://b.example.test'),
        );
        final epRemoteC = MediaSourceEndpoint(
          endpointId: 'ep-c',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.emby,
          displayName: 'Remote C (OK)',
          baseUri: Uri.parse('https://c.example.test'),
        );
        final epRemoteD = MediaSourceEndpoint(
          endpointId: 'ep-d',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.jellyfin,
          displayName: 'Remote D (Backup OK)',
          baseUri: Uri.parse('https://d.example.test'),
        );
        final epLocal = MediaSourceEndpoint(
          endpointId: 'ep-local',
          kind: MediaSourceKind.localFile,
          protocol: MediaSourceProtocol.localDirectory,
          displayName: 'Local Folder',
          baseUri: Uri.directory(tempDir.path),
        );
        for (final ep in [epDisabled, epRemoteA, epRemoteB, epRemoteC, epRemoteD, epLocal]) {
          await _seedEndpoint(repo, ep);
        }
        await _seedSeries(repo, seriesId: 's-multi', title: 'Frieren', now: t0);

        final srcDisabled = SourceItemRef(
          endpointId: 'ep-disabled',
          providerItemId: 'd1',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );
        final srcNoDirect = SourceItemRef(
          endpointId: 'ep-a',
          providerItemId: 'a-nodirect',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );
        final srcA = SourceItemRef(
          endpointId: 'ep-a',
          providerItemId: 'a-401',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );
        final srcB = SourceItemRef(
          endpointId: 'ep-b',
          providerItemId: 'b-302',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );
        final srcC = SourceItemRef(
          endpointId: 'ep-c',
          providerItemId: 'c-ok',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );
        final srcD = SourceItemRef(
          endpointId: 'ep-d',
          providerItemId: 'd-ok',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );

        for (final entry in [
          (srcDisabled, true),
          (srcNoDirect, false),
          (srcA, true),
          (srcB, true),
          (srcC, true),
          (srcD, true),
        ]) {
          await _seedScanItem(
            repo,
            endpointId: entry.$1.endpointId,
            scanSessionId: 'scan-multi',
            item: entry.$1,
            facts: SourceItemFacts(
              sourceKey: entry.$1.key,
              availability: SourceItemAvailability.available,
              directPlay: entry.$2,
            ),
            metadata: EpisodeMetadataPatch(
              seriesCanonicalId: 's-multi',
              episodeKey: 's1e1',
              title: 'Frieren EP01',
              seasonNumber: 1,
              episodeNumber: 1,
              durationMs: 1440000,
            ),
          );
        }

        final adapterA = _FakeRemoteAdapter(
          endpoint: epRemoteA,
          resolveHandler: (_) async => throw PlaybackConnectionFailure(
            ConnectionReport(status: ConnectionStatus.authFailed),
          ),
        );
        final adapterB = _FakeRemoteAdapter(
          endpoint: epRemoteB,
          resolveHandler: (_) async => throw PlaybackConnectionFailure(
            ConnectionReport(status: ConnectionStatus.redirectedCrossOrigin),
          ),
        );
        final adapterC = _FakeRemoteAdapter(
          endpoint: epRemoteC,
          resolveHandler: (ref) async =>
              MediaOpenRequest(uri: 'https://c.example.test/${ref.providerItemId}.mkv'),
        );
        final adapterD = _FakeRemoteAdapter(
          endpoint: epRemoteD,
          resolveHandler: (ref) async =>
              MediaOpenRequest(uri: 'https://d.example.test/${ref.providerItemId}.mkv'),
        );
        final adapters = <String, RemoteMediaSourceAdapter>{
          'ep-a': adapterA,
          'ep-b': adapterB,
          'ep-c': adapterC,
          'ep-d': adapterD,
        };

        final backend = MultiSourceTestBackend();
        final clock = _FakePlaybackClock();
        final explicitTimeline = StreamTimelineEvidence(
          fingerprint: 's-multi-s1e1-v1',
          trackId: 'main',
          trusted: true,
        );
        StreamIdentity? explicitSameVersion(
          LogicalEpisodeKey episode,
          SourceItemRef source,
          SourceItemFacts? facts,
        ) {
          if (episode.resolvedSeriesId != 's-multi' ||
              episode.episodeKey != 's1e1') {
            return null;
          }
          if (source.endpointId != 'ep-c' && source.endpointId != 'ep-d') {
            return null;
          }
          return StreamIdentity(
            episode: episode,
            sourceKey: source.key,
            assetRevision: 'asset-multi-r1',
            bindingRevision: 'bind-multi-r1',
            timeline: explicitTimeline,
          );
        }

        final controller = VelaPlayerController(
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
          dataDir: dataDir,
          remoteAdapterFactory: (ep, _) => adapters[ep.endpointId],
          watchElapsedMs: clock.call,
          nowUtc: () => DateTime.utc(2026, 4, 2, 11, 0),
          streamIdentityResolver: explicitSameVersion,
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        // 1. Open-time failover: disabled & non-directPlay skipped; A(401) & B(302) fail over to C!
        final logicalKey = LogicalEpisodeKey('s-multi', 's1e1');
        final res = await controller.openLogicalEpisode(logicalKey, showToast: false);
        expect(res.succeeded, isTrue);
        expect(res.activeSource?.key, srcC.key);
        final remoteEntry = controller.localQueueSnapshot().entries.single;
        expect(remoteEntry.logicalEpisodeKey, logicalKey);
        expect(remoteEntry.item.providerId, srcC.endpointId);
        expect(remoteEntry.localPath, isNull);
        expect(remoteEntry.item.locator, isNot(backend.openRequests.last.uri));
        expect(controller.mediaVisible, isTrue);
        final snapAfterOpen = controller.multiSourcePlayback.activeSessionNotifier.value!;
        expect(snapAfterOpen.failedSources, containsAll([srcA.key, srcB.key]));

        // 2. Watch 20s on Remote C (below 30s gate -> 0 reports).
        const uriC = 'https://c.example.test/c-ok.mkv';
        for (var sec = 5; sec <= 20; sec += 5) {
          clock.advance(5000);
          backend.emitState(
            PlaybackState(
              status: PlaybackStatus.playing,
              currentUri: uriC,
              tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
              position: Duration(seconds: sec),
              duration: const Duration(minutes: 24),
            ),
          );
        }
        await pumpEventQueue();
        expect(controller.multiSourcePlayback.activeWatchedMs, 20000);
        expect(controller.multiSourcePlayback.isCurrentWatchEligible, isFalse);
        expect(adapterC.receivedReports, isEmpty);

        // 3. Mid-playback PlaybackStatus.error automatically fails over from Remote C -> Remote D
        //    on the SAME logical episode while retaining watchedMs == 20,000ms!
        final playingDelivered = Completer<PlaybackReportPayload>();
        adapterD.onReport = (payload) {
          if (payload.event == PlaybackReportEvent.playing &&
              !playingDelivered.isCompleted) {
            playingDelivered.complete(payload);
          }
        };
        // activeSource changes before backend.open. Wait for the successful
        // queue publication so the next samples belong to D's generation.
        final openedD = Completer<void>();
        void onQueueChanged() {
          final current = controller.queueListenable.value.current;
          if (!openedD.isCompleted && current?.item.providerId == srcD.endpointId) {
            openedD.complete();
          }
        }
        controller.queueListenable.addListener(onQueueChanged);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.error,
            currentUri: uriC,
            position: Duration(seconds: 20),
            duration: Duration(minutes: 24),
          ),
        );
        try {
          await openedD.future.timeout(const Duration(seconds: 3));
        } finally {
          controller.queueListenable.removeListener(onQueueChanged);
        }
        expect(controller.multiSourcePlayback.activeSource?.key, srcD.key);
        expect(controller.multiSourcePlayback.activeWatchedMs, 20000);

        // Watch 10s more on Remote D -> crosses 30,000ms 1A threshold and auto-dispatches Playing
        // (without any manual flushPendingReports call!).
        const uriD = 'https://d.example.test/d-ok.mkv';
        clock.advance(5000);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uriD,
            tracks: [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
            position: Duration(seconds: 25),
            duration: Duration(minutes: 24),
          ),
        );
        clock.advance(5000);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uriD,
            position: Duration(seconds: 30),
            duration: Duration(minutes: 24),
          ),
        );
        final autoPlaying =
            await playingDelivered.future.timeout(const Duration(seconds: 3));
        expect(autoPlaying.event, PlaybackReportEvent.playing);
        await controller.multiSourcePlayback.drainPendingCommits();

        expect(controller.multiSourcePlayback.activeWatchedMs, 30000);
        expect(controller.localQueueSnapshot().current!.item.providerId, srcD.endpointId);
        expect(controller.multiSourcePlayback.isCurrentWatchEligible, isTrue);
        expect(
          adapterD.receivedReports.map((r) => r.event).toList(),
          equals([PlaybackReportEvent.playing]),
        );

        // +10s continuous play -> Progress
        clock.advance(10000);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uriD,
            position: Duration(seconds: 40),
            duration: Duration(minutes: 24),
          ),
        );
        await controller.multiSourcePlayback.drainPendingCommits();
        await controller.workspaceLibrary.flushPendingReports();
        // Pause -> immediate Progress(paused: true)
        clock.advance(1000);
        backend.emitState(
          const PlaybackState(
            status: PlaybackStatus.paused,
            currentUri: uriD,
            position: Duration(seconds: 40),
            duration: Duration(minutes: 24),
          ),
        );
        await controller.multiSourcePlayback.drainPendingCommits();
        await controller.workspaceLibrary.flushPendingReports();
        // Close at 40s / 24m -> SQLite persisted + Stopped(played: false!)
        await controller.closeCurrentMedia();
        await controller.multiSourcePlayback.drainPendingCommits();
        await controller.workspaceLibrary.flushPendingReports();

        expect(
          adapterD.receivedReports.map((r) => r.event).toList(),
          equals([
            PlaybackReportEvent.playing,
            PlaybackReportEvent.progress,
            PlaybackReportEvent.progress,
            PlaybackReportEvent.stopped,
          ]),
        );
        expect(adapterD.receivedReports[2].paused, isTrue);
        expect(adapterD.receivedReports.last.played, isFalse);

        final epAfter = await repo.readCatalogSnapshot(
          (view) async => (await view.episodes('s-multi')).single,
        );
        expect(controller.workspaceLibrary.activityListenable.value?.episode, logicalKey);
        expect(epAfter.lastPositionMs, 40000);
        expect(epAfter.watchedMs, 40000);
        expect(epAfter.completed, isFalse);
        expect(epAfter.revision, greaterThanOrEqualTo(4));

        // 4. Offline durability + stale ACK protection + online flush.
        adapterD.reportStatus = ConnectionStatus.unreachable;
        adapterD.receivedReports.clear();
        await controller.openLogicalEpisode(
          logicalKey,
          preferredSource: srcD,
          showToast: false,
        );
        for (var sec = 45; sec <= 75; sec += 10) {
          clock.advance(10000);
          backend.emitState(
            PlaybackState(
              status: PlaybackStatus.playing,
              currentUri: uriD,
              tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
              position: Duration(seconds: sec),
              duration: const Duration(minutes: 24),
            ),
          );
        }
        await controller.closeCurrentMedia();
        await pumpEventQueue();

        final outboxOffline = await repo.readCatalogSnapshot(
          (view) => view.pendingPlaybackReports(endpointId: 'ep-d'),
        );
        expect(outboxOffline, hasLength(1));
        expect(outboxOffline.single.event, PlaybackReportEvent.stopped);
        final latestRev = outboxOffline.single.revision;

        // Stale ACK (revision - 1) must NOT delete the newer pending report.
        await repo.catalogTransaction((tx) async {
          await tx.ackPendingPlaybackReport(
            outboxOffline.single.reportKey,
            latestRev - 1,
          );
        });
        final afterStaleAck = await repo.readCatalogSnapshot(
          (view) => view.pendingPlaybackReports(endpointId: 'ep-d'),
        );
        expect(afterStaleAck, hasLength(1));

        // Come back online -> flushPendingReports delivers and clears outbox.
        adapterD.reportStatus = ConnectionStatus.ok;
        adapterD.receivedReports.clear();
        final flushResult =
            await controller.workspaceLibrary.flushPendingReports();
        expect(flushResult?.acknowledged, 1);
        expect(
          await repo.readCatalogSnapshot(
            (view) => view.pendingPlaybackReports(endpointId: 'ep-d'),
          ),
          isEmpty,
        );

        // 5. A reliable prior choice survives a rescan, but manual local wins.
        final localVideo = File(p.join(tempDir.path, 'Frieren_01.mkv'))
          ..writeAsBytesSync([0, 1, 2, 3]);
        final srcLocal = SourceItemRef(
          endpointId: 'ep-local',
          providerItemId: localVideo.path,
          kind: MediaSourceKind.localFile,
          locator: localVideo.path,
          seriesCanonicalId: 's-multi',
          episodeKey: 's1e1',
        );
        await _seedScanItem(
          repo,
          endpointId: 'ep-local',
          scanSessionId: 'scan-local',
          item: srcLocal,
          facts: SourceItemFacts(
            sourceKey: srcLocal.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 's-multi',
            episodeKey: 's1e1',
            title: 'Frieren EP01',
            seasonNumber: 1,
            episodeNumber: 1,
            durationMs: 1440000,
          ),
        );
        controller.multiSourcePlayback.clearFailedSources(logicalKey);
        final continued = await controller.openLogicalEpisode(logicalKey, showToast: false);
        expect(continued.succeeded, isTrue);
        expect(continued.activeSource?.key, srcD.key);
        await controller.closeCurrentMedia();
        final localWin = await controller.openLogicalEpisode(
          logicalKey, preferredSource: srcLocal, showToast: false,
        );
        expect(localWin.succeeded, isTrue);
        expect(localWin.activeSource?.kind, MediaSourceKind.localFile);
        expect(localWin.activeSource?.key, srcLocal.key);
        expect(controller.localQueueSnapshot().current!.localPath, srcLocal.locator);
        await controller.closeCurrentMedia();

        // 6. All candidates failing returns structured failure and NEVER enters black stage.
        await _seedSeries(repo, seriesId: 's-fail', title: 'Broken', now: t0);
        final srcOnlyFail = SourceItemRef(
          endpointId: 'ep-a',
          providerItemId: 'a-only-fail',
          kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: 's-fail',
          episodeKey: 's1e1',
        );
        await _seedScanItem(
          repo,
          endpointId: 'ep-a',
          scanSessionId: 'scan-fail',
          item: srcOnlyFail,
          facts: SourceItemFacts(
            sourceKey: srcOnlyFail.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 's-fail',
            episodeKey: 's1e1',
            title: 'Broken EP01',
            seasonNumber: 1,
            episodeNumber: 1,
            durationMs: 1440000,
          ),
        );
        final failRes = await controller.openLogicalEpisode(
          LogicalEpisodeKey('s-fail', 's1e1'),
          showToast: false,
        );
        expect(failRes.outcome, MultiSourcePlaybackOutcome.failed);
        expect(failRes.connectionStatus, ConnectionStatus.authFailed);
        expect(controller.mediaVisible, isFalse);
      },
    );

    test(
      '6-state tap-to-play openSeriesAction covers unwatched, watching, upNext, completed->drawer, new episode, movie replay, and unavailable',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_6state_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 3, 10, 0);
        final localEp = MediaSourceEndpoint(
          endpointId: 'local-1',
          kind: MediaSourceKind.localFile,
          protocol: MediaSourceProtocol.localDirectory,
          displayName: 'Local',
          baseUri: Uri.directory(tempDir.path),
        );
        await _seedEndpoint(repo, localEp);
        await _seedSeries(repo, seriesId: 's-tv', title: 'TV Show', now: t0);
        await _seedSeries(repo, seriesId: 's-movie', title: 'Movie', now: t0);
        await _seedSeries(repo, seriesId: 's-empty', title: 'Empty', now: t0);

        File makeFile(String name) =>
            File(p.join(tempDir.path, name))..writeAsBytesSync([1, 2, 3]);

        Future<void> addEp(
          String seriesId,
          String epKey,
          int epNum,
          File f,
        ) async {
          final ref = SourceItemRef(
            endpointId: 'local-1',
            providerItemId: f.path,
            kind: MediaSourceKind.localFile,
            locator: f.path,
            seriesCanonicalId: seriesId,
            episodeKey: epKey,
          );
          await _seedScanItem(
            repo,
            endpointId: 'local-1',
            scanSessionId: 'scan-$seriesId-$epKey',
            item: ref,
            facts: SourceItemFacts(
              sourceKey: ref.key,
              availability: SourceItemAvailability.available,
              directPlay: true,
            ),
            metadata: EpisodeMetadataPatch(
              seriesCanonicalId: seriesId,
              episodeKey: epKey,
              title: '$seriesId $epKey',
              seasonNumber: 1,
              episodeNumber: epNum,
              durationMs: 1000000,
            ),
          );
        }

        final f1 = makeFile('tv_01.mkv');
        final f2 = makeFile('tv_02.mkv');
        final fMovie = makeFile('movie.mkv');
        await addEp('s-tv', 's1e1', 1, f1);
        await addEp('s-tv', 's1e2', 2, f2);
        await addEp('s-movie', 'm1', 1, fMovie);

        final backend = MultiSourceTestBackend();
        final controller = VelaPlayerController(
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
          dataDir: dataDir,
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        // State 1: Unwatched -> plays EP01 from 0.
        final r1 = await controller.openSeriesAction('s-tv', showToast: false);
        expect(r1.outcome, MultiSourcePlaybackOutcome.playing);
        expect(r1.logicalEpisode, LogicalEpisodeKey('s-tv', 's1e1'));
        expect(backend.openRequests.last.startPosition, Duration.zero);
        await controller.closeCurrentMedia();

        // State 2: Watching EP01 at 320s -> starts at 315s with bookmark intact.
        await repo.catalogTransaction((tx) async {
          await tx.commitProgress(
            ProgressCommit(
              episode: LogicalEpisodeKey('s-tv', 's1e1'),
              positionMs: 320000,
              durationMs: 1000000,
              watchedMs: 320000,
              revision: 1,
              updatedAt: t0.add(const Duration(minutes: 5)),
            ),
          );
        });
        final r2 = await controller.openSeriesAction('s-tv', showToast: false);
        expect(r2.outcome, MultiSourcePlaybackOutcome.playing);
        expect(r2.logicalEpisode, LogicalEpisodeKey('s-tv', 's1e1'));
        expect(
          backend.openRequests.last.startPosition,
          const Duration(milliseconds: 315000),
        );
        backend.emitState(backend.currentState.copyWith(
          tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
          position: const Duration(seconds: 316),
        ));
        await controller.closeCurrentMedia();
        final bookmark = await controller.workspaceLibrary.resolveSeriesAction('s-tv');
        expect(bookmark.startPositionMs, 320000);
        await controller.openSeriesAction('s-tv', showToast: false);
        expect(backend.openRequests.last.startPosition, const Duration(seconds: 320));
        await controller.closeCurrentMedia();

        // State 3: EP01 completed (explicit EOF) -> plays EP02 from 0.
        await repo.catalogTransaction((tx) async {
          await tx.commitProgress(
            ProgressCommit(
              episode: LogicalEpisodeKey('s-tv', 's1e1'),
              positionMs: 950000,
              durationMs: 1000000,
              watchedMs: 950000,
              revision: 2,
              eof: true,
              updatedAt: t0.add(const Duration(minutes: 10)),
            ),
          );
        });
        final r3 = await controller.openSeriesAction('s-tv', showToast: false);
        expect(r3.outcome, MultiSourcePlaybackOutcome.playing);
        expect(r3.logicalEpisode, LogicalEpisodeKey('s-tv', 's1e2'));
        expect(backend.openRequests.last.startPosition, Duration.zero);
        await controller.closeCurrentMedia();

        // State 4: All episodes completed -> opens drawer, does NOT enter black stage.
        await repo.catalogTransaction((tx) async {
          await tx.commitProgress(
            ProgressCommit(
              episode: LogicalEpisodeKey('s-tv', 's1e2'),
              positionMs: 980000,
              durationMs: 1000000,
              watchedMs: 980000,
              revision: 1,
              eof: true,
              updatedAt: t0.add(const Duration(minutes: 20)),
            ),
          );
        });
        final r4 = await controller.openSeriesAction('s-tv', showToast: false);
        expect(r4.outcome, MultiSourcePlaybackOutcome.openDrawer);
        expect(controller.mediaVisible, isFalse);

        // State 5: New EP03 added after completion -> plays EP03 from 0.
        final f3 = makeFile('tv_03.mkv');
        await addEp('s-tv', 's1e3', 3, f3);
        final r5 = await controller.openSeriesAction('s-tv', showToast: false);
        expect(r5.outcome, MultiSourcePlaybackOutcome.playing);
        expect(r5.logicalEpisode, LogicalEpisodeKey('s-tv', 's1e3'));
        await controller.closeCurrentMedia();

        // State 6a: Completed movie -> replays from 0.
        await repo.catalogTransaction((tx) async {
          await tx.commitProgress(
            ProgressCommit(
              episode: LogicalEpisodeKey('s-movie', 'm1'),
              positionMs: 980000,
              durationMs: 1000000,
              watchedMs: 980000,
              revision: 1,
              eof: true,
              updatedAt: t0.add(const Duration(minutes: 25)),
            ),
          );
        });
        final r6 = await controller.openSeriesAction(
          's-movie',
          isMovie: true,
          showToast: false,
        );
        expect(r6.outcome, MultiSourcePlaybackOutcome.playing);
        expect(r6.logicalEpisode, LogicalEpisodeKey('s-movie', 'm1'));
        expect(backend.openRequests.last.startPosition, Duration.zero);
        await controller.closeCurrentMedia();

        // State 6b: Unavailable series -> returns unavailable without entering black stage.
        final rUnavail =
            await controller.openSeriesAction('s-empty', showToast: false);
        expect(rUnavail.outcome, MultiSourcePlaybackOutcome.unavailable);
        expect(controller.mediaVisible, isFalse);
      },
    );

    test(
      'Authenticated external subtitles mount safely by generation/source/version, never block video, and pass M2-R05 credential sentinel zero-hit audit',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousOverrides);

        final tempDir = await Directory.systemTemp.createTemp('vela_w4_subsec_');
        addTearDown(() => tempDir.delete(recursive: true));

        // High-entropy credential sentinel (M2-R05).
        final rng = Random.secure();
        final secretBytes = List<int>.generate(16, (_) => rng.nextInt(256));
        final secretPass =
            'VelaSec_${base64UrlEncode(secretBytes).replaceAll('=', '')}!@#';
        const username = 'alice_w4';
        final basicB64 = base64Encode(utf8.encode('$username:$secretPass'));
        final urlEncodedSecret = Uri.encodeComponent(secretPass);
        final sentinels = <String>[secretPass, basicB64, urlEncodedSecret];

        // Real loopback HTTP server simulating WebDAV (1st endpoint 401, 2nd endpoint 200 + .ass subtitle).
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        final baseUrl = 'http://127.0.0.1:${server.port}';

        server.listen((HttpRequest req) async {
          final auth = req.headers.value(HttpHeaders.authorizationHeader);
          if (req.uri.path.startsWith('/fail401')) {
            req.response.statusCode = HttpStatus.unauthorized;
            await req.response.close();
            return;
          }
          if (auth != 'Basic $basicB64') {
            req.response.statusCode = HttpStatus.unauthorized;
            await req.response.close();
            return;
          }
          if (req.method == 'PROPFIND') {
            req.response.statusCode = 207;
            req.response.headers.contentType = ContentType('application', 'xml');
            req.response.write('''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/ok/Show/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/ok/Show/Ep01.mkv</D:href>
    <D:propstat><D:prop><D:getcontentlength>1024</D:getcontentlength><D:getetag>"v-etag-1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/ok/Show/Ep01.zh.ass</D:href>
    <D:propstat><D:prop><D:getcontentlength>64</D:getcontentlength><D:getetag>"sub-etag-1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''');
            await req.response.close();
            return;
          }
          if (req.method == 'HEAD' || req.method == 'GET') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(HttpHeaders.etagHeader, '"v-etag-1"');
            if (req.method == 'GET') {
              req.response.write('[Script Info]\nTitle: Test\n');
            }
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.methodNotAllowed;
          await req.response.close();
        });

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final credStore = MemoryCredentialStore();
        final t0 = DateTime.utc(2026, 4, 4, 10, 0);
        final epFail = MediaSourceEndpoint(
          endpointId: 'dav-fail',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.webdav,
          displayName: 'DAV Fail',
          baseUri: Uri.parse('$baseUrl/fail401'),
          credentialRef: 'cred-dav-fail',
        );
        final epOk = MediaSourceEndpoint(
          endpointId: 'dav-ok',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.webdav,
          displayName: 'DAV OK',
          baseUri: Uri.parse('$baseUrl/ok'),
          credentialRef: 'cred-dav-ok',
        );
        await writeEndpointCredential(
          credStore,
          'cred-dav-fail',
          RemoteCredentialPayload(username: username, password: secretPass),
          endpoint: epFail,
        );
        await writeEndpointCredential(
          credStore,
          'cred-dav-ok',
          RemoteCredentialPayload(username: username, password: secretPass),
          endpoint: epOk,
        );
        await _seedEndpoint(repo, epFail);
        await _seedEndpoint(repo, epOk);
        await _seedSeries(repo, seriesId: 's-dav', title: 'DAV Show', now: t0);

        final srcFail = SourceItemRef(
          endpointId: 'dav-fail',
          providerItemId: '/fail401/Show/Ep01.mkv',
          kind: MediaSourceKind.privateCloud,
          locator: '$baseUrl/fail401/Show/Ep01.mkv',
          seriesCanonicalId: 's-dav',
          episodeKey: 's1e1',
        );
        final srcOk = SourceItemRef(
          endpointId: 'dav-ok',
          providerItemId: '/ok/Show/Ep01.mkv',
          kind: MediaSourceKind.privateCloud,
          locator: '$baseUrl/ok/Show/Ep01.mkv',
          seriesCanonicalId: 's-dav',
          episodeKey: 's1e1',
        );
        await _seedScanItem(
          repo,
          endpointId: 'dav-fail',
          scanSessionId: 'scan-dav',
          item: srcFail,
          facts: SourceItemFacts(
            sourceKey: srcFail.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 's-dav',
            episodeKey: 's1e1',
            title: 'Ep01',
            seasonNumber: 1,
            episodeNumber: 1,
            durationMs: 1440000,
          ),
        );
        await _seedScanItem(
          repo,
          endpointId: 'dav-ok',
          scanSessionId: 'scan-dav',
          item: srcOk,
          facts: SourceItemFacts(
            sourceKey: srcOk.key,
            availability: SourceItemAvailability.available,
            directPlay: true,
            etag: '"v-etag-1"',
          ),
          metadata: EpisodeMetadataPatch(
            seriesCanonicalId: 's-dav',
            episodeKey: 's1e1',
            title: 'Ep01',
            seasonNumber: 1,
            episodeNumber: 1,
            durationMs: 1440000,
          ),
        );

        final mountedCalls = <({
          int generation,
          SubtitleFetchDescriptor descriptor,
          SubtitleIdentity? Function() current,
          Uri uri,
          Map<String, String> headers,
        })>[];
        final mountReady = Completer<void>();
        var throwOnSubtitle = false;

        final backend = MultiSourceTestBackend();
        final history = LocalWatchHistoryStore(persistToDisk: false);
        final controller = VelaPlayerController(
          playerBackend: backend,
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: history,
          settingsStore: AppSettingsStore(persistToDisk: false),
          catalogRepository: repo,
          credentialStore: credStore,
          dataDir: dataDir,
          remoteAdapterFactory: (ep, creds) => WebdavMediaSourceAdapter(
            endpoint: ep,
            credentialStore: creds,
          ),
          externalSubtitleMount: ({
            required int generation,
            required SubtitleFetchDescriptor descriptor,
            required SubtitleIdentity? Function() current,
            required Uri uri,
            required Map<String, String> headers,
          }) async {
            mountedCalls.add((
              generation: generation,
              descriptor: descriptor,
              current: current,
              uri: uri,
              headers: Map<String, String>.from(headers),
            ));
            if (!mountReady.isCompleted) mountReady.complete();
            if (throwOnSubtitle) {
              throw StateError('subtitle mount failure must not block video');
            }
            return true;
          },
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        // Failover from dav-fail (401) -> dav-ok (200) and mount authenticated .ass subtitle.
        final res = await controller.openLogicalEpisode(
          LogicalEpisodeKey('s-dav', 's1e1'),
          showToast: false,
        );
        expect(res.succeeded, isTrue);
        expect(res.activeSource?.key, srcOk.key);
        await mountReady.future.timeout(const Duration(seconds: 5));

        expect(mountedCalls, hasLength(1));
        final call = mountedCalls.single;
        expect(call.uri.path, endsWith('/ok/Show/Ep01.zh.ass'));
        expect(call.headers['Authorization'], 'Basic $basicB64');
        final beforeId = call.current();
        expect(beforeId, isNotNull);
        expect(beforeId!.generation, call.generation);
        expect(beforeId.sourceKey, srcOk.key);
        expect(beforeId.version, call.descriptor.version);

        // Version bump invalidates current identity immediately.
        controller.multiSourcePlayback.invalidateExternalSubtitles();
        expect(call.current()?.version, isNot(call.descriptor.version));

        // Closing media invalidates current() -> null!
        await controller.closeCurrentMedia();
        expect(call.current(), isNull);

        // Subtitle mount error never blocks video playback.
        throwOnSubtitle = true;
        final res2 = await controller.openLogicalEpisode(
          LogicalEpisodeKey('s-dav', 's1e1'),
          preferredSource: srcOk,
          showToast: false,
        );
        expect(res2.succeeded, isTrue);
        expect(controller.mediaVisible, isTrue);
        await controller.closeCurrentMedia();

        // M2-R05 Sentinel Zero-Hit Audit across logs, diagnostics, toast, history, and SQLite DB/WAL!
        final diagText = controller.formatDiagnosticsReport(120.0);
        final logText = controller.recentLogs.map((l) => l.message).join('\n');
        final toastText =
            '${controller.activeToast?.title ?? ''} ${controller.activeToast?.subtitle ?? ''}';
        final statusText = controller.statusMessage;
        final historyText = jsonEncode(
          history.entries.map((e) => '${e.locator} ${e.displayTitle}').toList(),
        );
        for (final needle in sentinels) {
          expect(diagText.contains(needle), isFalse, reason: 'diagnostics leaked sentinel');
          expect(logText.contains(needle), isFalse, reason: 'logs leaked sentinel');
          expect(toastText.contains(needle), isFalse, reason: 'toast leaked sentinel');
          expect(statusText.contains(needle), isFalse, reason: 'status leaked sentinel');
          expect(historyText.contains(needle), isFalse, reason: 'history leaked sentinel');
        }
        // Scan SQLite DB + WAL raw bytes for sentinel & temp subtitle paths.
        final dbDir = Directory(dataDir.rootPath);
        final dbFiles = dbDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('library.db'));
        for (final file in dbFiles) {
          final text = latin1.decode(file.readAsBytesSync(), allowInvalid: true);
          for (final needle in sentinels) {
            expect(
              text.contains(needle),
              isFalse,
              reason: '${p.basename(file.path)} leaked credential sentinel',
            );
          }
          expect(
            text.contains('vela_ext_sub'),
            isFalse,
            reason: 'temp subtitle path persisted in SQLite',
          );
        }
      },
    );

    test(
      'M2-R10 Cold-start protection: constructing controller performs 0 SQLite opens, 0 scans, and 0 remote probes before first frame',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_cold_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        var remoteFactoryCalls = 0;
        final library = DesktopLibrary(dataDir);
        final controller = VelaPlayerController(
          playerBackend: MultiSourceTestBackend(),
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: library.history,
          library: library,
          settingsStore: AppSettingsStore(persistToDisk: false),
          credentialStore: MemoryCredentialStore(),
          dataDir: dataDir,
          remoteAdapterFactory: (ep, creds) {
            remoteFactoryCalls++;
            return null;
          },
        );
        addTearDown(controller.dispose);

        expect(File(dataDir.child('library.db')).existsSync(), isFalse);
        expect(controller.workspaceLibrary.currentRepository, isNull);
        expect(remoteFactoryCalls, 0);
      },
    );
  });
}
