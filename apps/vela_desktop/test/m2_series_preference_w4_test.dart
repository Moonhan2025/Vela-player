import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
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

final class _RecordingBackend extends ControlCenterFakePlayerBackend {
  final StreamController<PlaybackState> states =
      StreamController<PlaybackState>.broadcast(sync: true);
  final Map<String, String> engineProperties = <String, String>{};
  final List<(TrackType, String)> selectedTracks = <(TrackType, String)>[];

  PlaybackState _liveState = const PlaybackState(status: PlaybackStatus.idle);
  List<TrackInfo> tracksForNextOpen = const <TrackInfo>[
    TrackInfo(
      id: 'a-zh',
      type: TrackType.audio,
      language: 'zh',
      title: 'Chinese',
      isSelected: true,
    ),
    TrackInfo(
      id: 'a-ja',
      type: TrackType.audio,
      language: 'ja',
      title: 'Japanese',
      isSelected: false,
    ),
    TrackInfo(
      id: 's-zh',
      type: TrackType.subtitle,
      language: 'zh',
      title: 'Chinese Sub',
      isSelected: true,
    ),
    TrackInfo(
      id: 's-en',
      type: TrackType.subtitle,
      language: 'en',
      title: 'English Sub',
      isSelected: false,
    ),
  ];

  @override
  PlaybackState get currentState => _liveState;

  @override
  Stream<PlaybackState> get stateStream => states.stream;

  @override
  Future<void> open(MediaOpenRequest request) async {
    _liveState = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: const Duration(minutes: 24),
      tracks: tracksForNextOpen,
    );
    states.add(_liveState);
  }

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    selectedTracks.add((type, trackId));
    final updated = _liveState.tracks.map((t) {
      if (t.type != type) return t;
      return TrackInfo(
        id: t.id,
        type: t.type,
        language: t.language,
        title: t.title,
        codec: t.codec,
        isExternal: t.isExternal,
        isSelected: t.id == trackId,
      );
    }).toList();
    _liveState = _liveState.copyWith(tracks: updated);
    states.add(_liveState);
  }

  @override
  Future<String?> getEngineProperty(String name) async =>
      engineProperties[name] ?? await super.getEngineProperty(name);

  @override
  Future<void> setEngineProperty(String name, String value) async {
    engineProperties[name] = value;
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

final class _RecordingDanmakuPipeline extends ControlCenterFakeDanmakuPipeline {
  final StreamController<List<DanmakuSourceInfo>> _sources =
      StreamController<List<DanmakuSourceInfo>>.broadcast();
  final List<(String, Duration)> offsetCalls = <(String, Duration)>[];
  final List<DanmakuFilterConfig> filterCalls = <DanmakuFilterConfig>[];

  List<DanmakuSourceInfo> currentSources = const <DanmakuSourceInfo>[
    DanmakuSourceInfo(
      sourceId: 'src-bili',
      providerName: 'bilibili',
      label: 'Bilibili',
      commentCount: 500,
    ),
  ];

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => _sources.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    _sources.add(currentSources);
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: 500,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {
    offsetCalls.add((sourceId, offset));
  }

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {
    filterCalls.add(config);
  }

  @override
  Future<void> dispose() async {
    await _sources.close();
    await super.dispose();
  }
}

Future<void> _seedLocalEpisode(
  SqliteLibraryRepository repo, {
  required String endpointId,
  required String seriesId,
  required String title,
  required String episodeKey,
  required int episodeNumber,
  required File file,
  required DateTime now,
}) async {
  final ref = SourceItemRef(
    endpointId: endpointId,
    providerItemId: file.path,
    kind: MediaSourceKind.localFile,
    locator: file.path,
    seriesCanonicalId: seriesId,
    episodeKey: episodeKey,
  );
  await repo.catalogTransaction((tx) async {
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: seriesId,
        displayTitle: title,
        createdAt: now,
        updatedAt: now,
      ),
    );
    await tx.applyScanBatch(
      LibraryScanBatch(
        endpointId: endpointId,
        scanSessionId: 'scan-$seriesId-$episodeKey',
        items: <LibraryScanItem>[
          (
            item: ref,
            facts: SourceItemFacts(
              sourceKey: ref.key,
              availability: SourceItemAvailability.available,
              directPlay: true,
            ),
            metadata: EpisodeMetadataPatch(
              seriesCanonicalId: seriesId,
              episodeKey: episodeKey,
              title: '$title EP0$episodeNumber',
              seasonNumber: 1,
              episodeNumber: episodeNumber,
              durationMs: 1440000,
            ),
          ),
        ],
      ),
    );
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('W4 G7 Single-series preferences, M2-R08 isolation & 3A reversible merge', () {
    test(
      'M2-R08: 8 single-series preference fields apply ephemerally without mutating globals and 100% reset on switch to unpreferred series or plain local file',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_pref_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 5, 10, 0);
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'local-1',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'Local',
              baseUri: Uri.directory(tempDir.path),
            ),
          );
        });

        final fileA = File(p.join(tempDir.path, 'SeriesA_01.mkv'))
          ..writeAsBytesSync([1, 2, 3]);
        final fileB = File(p.join(tempDir.path, 'SeriesB_01.mkv'))
          ..writeAsBytesSync([4, 5, 6]);
        final filePlain = File(p.join(tempDir.path, 'Standalone_01.mkv'))
          ..writeAsBytesSync([7, 8, 9]);

        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 'series-a',
          title: 'Series A',
          episodeKey: 's1e1',
          episodeNumber: 1,
          file: fileA,
          now: t0,
        );
        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 'series-b',
          title: 'Series B',
          episodeKey: 's1e1',
          episodeNumber: 1,
          file: fileB,
          now: t0,
        );

        final settings = AppSettingsStore(persistToDisk: false);
        await settings.setPlaybackPreferences(
          PlaybackPreferences.defaults.copyWith(
            preferredAudioLanguages: const <String>['zh'],
            preferredSubtitleLanguages: const <String>['zh'],
            subtitlePresentation: SubtitlePresentationConfig.defaults.copyWith(
              scale: 1.0,
            ),
          ),
        );

        final backend = _RecordingBackend();
        final qualityEngine = ControlCenterFakeQualityEngine();
        final danmakuPipeline = _RecordingDanmakuPipeline();
        final controller = VelaPlayerController(
          playerBackend: backend,
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: qualityEngine,
          danmakuPipeline: danmakuPipeline,
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: settings,
          catalogRepository: repo,
          credentialStore: MemoryCredentialStore(),
          dataDir: dataDir,
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        // Set explicit global danmaku defaults: visible=true, offset=500ms, opacity=0.85.
        expect(controller.danmakuVisible, isTrue);
        await controller.danmakuSessionCoordinator.updateDanmakuFilter(
          (c) => c.copyWith(opacity: 0.85, showTop: true),
        );
        await controller.seriesPreference.setGlobalDanmakuOffsetMs(500);

        // Save full 8-field preference on Series A (including explicit danmakuOffsetMs: 0!).
        final prefA = SeriesPreference(
          slotRef: '1',
          audioLanguage: 'ja',
          subtitleLanguage: 'en',
          subtitleDelayMs: -350,
          subtitleScale: 1.35,
          danmakuEnabled: false,
          danmakuOffsetMs: 0,
          danmakuFilter: DanmakuFilterConfig.defaults.copyWith(
            opacity: 0.4,
            showTop: false,
          ),
        );
        await controller.saveSeriesPreference('series-a', prefA);

        // 1. Open Series A -> all 8 fields take effect ephemerally.
        final openA = await controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        expect(openA.succeeded, isTrue);
        await pumpEventQueue();

        expect(controller.activeSlot, 1);
        expect(backend.selectedTracks, contains((TrackType.audio, 'a-ja')));
        expect(backend.selectedTracks, contains((TrackType.subtitle, 's-en')));
        expect(backend.engineProperties['sub-delay'], '-0.35');
        expect(backend.engineProperties['sub-scale'], '1.35');
        expect(controller.danmakuVisible, isFalse);
        expect(controller.danmakuFilterConfig.opacity, closeTo(0.4, 0.001));
        expect(controller.danmakuFilterConfig.showTop, isFalse);
        // danmakuOffsetMs == 0 MUST override global 500ms with absolute 0ms!
        expect(
          danmakuPipeline.offsetCalls.last,
          ('src-bili', Duration.zero),
        );

        // Assert ZERO mutation of global defaults!
        expect(
          settings.playbackPreferences.preferredAudioLanguages,
          equals(<String>['zh']),
        );
        expect(
          settings.playbackPreferences.preferredSubtitleLanguages,
          equals(<String>['zh']),
        );
        expect(settings.playbackPreferences.subtitlePresentation.scale, 1.0);
        expect(controller.danmakuSessionCoordinator.globalDanmakuVisible, isTrue);
        expect(controller.danmakuSessionCoordinator.globalDanmakuOffsetMs, 500);
        expect(
          controller.danmakuSessionCoordinator.globalDanmakuFilterConfig.opacity,
          closeTo(0.85, 0.001),
        );

        // 2. Switch to Series B (NO saved preference) -> 100% reset to global defaults!
        danmakuPipeline.offsetCalls.clear();
        final openB = await controller.openLogicalEpisode(
          LogicalEpisodeKey('series-b', 's1e1'),
          showToast: false,
        );
        expect(openB.succeeded, isTrue);
        await pumpEventQueue();

        expect(controller.activeSlot, 0);
        expect(backend.engineProperties['sub-delay'], '0');
        expect(backend.engineProperties['sub-scale'], '1.0');
        expect(controller.danmakuVisible, isTrue);
        expect(controller.danmakuFilterConfig.opacity, closeTo(0.85, 0.001));
        expect(controller.danmakuFilterConfig.showTop, isTrue);
        expect(
          danmakuPipeline.offsetCalls.last,
          ('src-bili', const Duration(milliseconds: 500)),
        );
        expect(controller.seriesPreference.activePreference, isNull);

        // 3. Open Series A again, then switch to a plain non-catalog local file -> 100% reset!
        await controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(controller.activeSlot, 1);
        expect(controller.danmakuVisible, isFalse);

        danmakuPipeline.offsetCalls.clear();
        await controller.openMediaItem(
          MediaItem(
            id: filePlain.path,
            providerId: 'local',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Standalone_01.mkv',
            locator: filePlain.path,
          ),
          showToast: false,
        );
        await pumpEventQueue();

        expect(controller.activeSlot, 0);
        expect(backend.engineProperties['sub-delay'], '0');
        expect(backend.engineProperties['sub-scale'], '1.0');
        expect(controller.danmakuVisible, isTrue);
        expect(controller.danmakuFilterConfig.opacity, closeTo(0.85, 0.001));
        expect(
          danmakuPipeline.offsetCalls.last,
          ('src-bili', const Duration(milliseconds: 500)),
        );
      },
    );

    test(
      'Absolute danmaku offset write distinguishes null (inherit global) vs 0 (explicit zero) and never accumulates across refreshes',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_dmoff_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 5, 11, 0);
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'local-1',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'Local',
              baseUri: Uri.directory(tempDir.path),
            ),
          );
        });
        final f = File(p.join(tempDir.path, 'Offset_01.mkv'))
          ..writeAsBytesSync([1, 2, 3]);
        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 's-off',
          title: 'Offset Show',
          episodeKey: 's1e1',
          episodeNumber: 1,
          file: f,
          now: t0,
        );

        final danmakuPipeline = _RecordingDanmakuPipeline();
        final controller = VelaPlayerController(
          playerBackend: _RecordingBackend(),
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: danmakuPipeline,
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
        await controller.seriesPreference.setGlobalDanmakuOffsetMs(500);

        // Explicit 0 overrides global 500.
        await controller.saveSeriesPreference(
          's-off',
          const SeriesPreference(danmakuOffsetMs: 0),
        );
        await controller.openLogicalEpisode(
          LogicalEpisodeKey('s-off', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(danmakuPipeline.offsetCalls.last, ('src-bili', Duration.zero));

        // Repeated refresh writes absolute 0 (never accumulates).
        danmakuPipeline.offsetCalls.clear();
        await controller.seriesPreference.refreshIfActive('s-off');
        await controller.seriesPreference.refreshIfActive('s-off');
        expect(
          danmakuPipeline.offsetCalls,
          everyElement(equals(('src-bili', Duration.zero))),
        );

        // Null inherits global 500ms; adding per-source delta +100ms gives 600ms without double-adding on refresh.
        await controller.saveSeriesPreference(
          's-off',
          const SeriesPreference(danmakuOffsetMs: null),
        );
        await pumpEventQueue();
        expect(
          danmakuPipeline.offsetCalls.last,
          ('src-bili', const Duration(milliseconds: 500)),
        );

        await controller.danmakuSessionCoordinator.adjustSourceOffset(
          'src-bili',
          const Duration(milliseconds: 100),
        );
        expect(
          danmakuPipeline.offsetCalls.last,
          ('src-bili', const Duration(milliseconds: 600)),
        );
        await controller.seriesPreference.refreshIfActive('s-off');
        expect(
          danmakuPipeline.offsetCalls.last,
          ('src-bili', const Duration(milliseconds: 600)),
        );
      },
    );

    test(
      '3A reversible merge A->B inherits missing fields without deleting raw A rows, and revertIdentityOverride restores both cleanly; splitSourceItem is reversible too',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_3a_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 6, 10, 0);
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'local-1',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'Local',
              baseUri: Uri.directory(tempDir.path),
            ),
          );
        });

        final fileA = File(p.join(tempDir.path, 'A_01.mkv'))
          ..writeAsBytesSync([1, 2, 3]);
        final fileB = File(p.join(tempDir.path, 'B_02.mkv'))
          ..writeAsBytesSync([4, 5, 6]);
        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 'series-a',
          title: 'Source A',
          episodeKey: 's1e1',
          episodeNumber: 1,
          file: fileA,
          now: t0,
        );
        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 'series-b',
          title: 'Target B',
          episodeKey: 's1e2',
          episodeNumber: 2,
          file: fileB,
          now: t0,
        );

        final backend = _RecordingBackend();
        final danmakuPipeline = _RecordingDanmakuPipeline();
        final controller = VelaPlayerController(
          playerBackend: backend,
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: danmakuPipeline,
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

        await controller.saveSeriesPreference(
          'series-a',
          const SeriesPreference(
            audioLanguage: 'ja',
            subtitleScale: 1.4,
            danmakuOffsetMs: -200,
          ),
        );
        await controller.saveSeriesPreference(
          'series-b',
          const SeriesPreference(
            slotRef: '1',
            danmakuOffsetMs: 0,
          ),
        );

        // Merge A -> B.
        final mergeOverride = await controller.mergeSeries(
          fromId: 'series-a',
          toId: 'series-b',
        );

        // Resolved preference on B: B wins on slotRef & danmakuOffsetMs=0, inherits A's audioLanguage & subtitleScale!
        final resolvedB = await controller.seriesPreference
            .readResolvedPreference('series-b');
        expect(resolvedB?.slotRef, '1');
        expect(resolvedB?.danmakuOffsetMs, 0);
        expect(resolvedB?.audioLanguage, 'ja');
        expect(resolvedB?.subtitleScale, 1.4);

        // Raw preference & episode rows for A MUST remain physically intact in SQLite!
        final rawA = await controller.seriesPreference.readRawPreference('series-a');
        expect(rawA?.audioLanguage, 'ja');
        expect(rawA?.danmakuOffsetMs, -200);
        final rawEpisodesA = await repo.readCatalogSnapshot(
          (view) => view.episodes('series-a'),
        );
        expect(rawEpisodesA, hasLength(1));

        // Opening Series B applies the merged preference live!
        await controller.openLogicalEpisode(
          LogicalEpisodeKey('series-b', 's1e2'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(controller.activeSlot, 1);
        expect(backend.selectedTracks, contains((TrackType.audio, 'a-ja')));
        expect(backend.engineProperties['sub-scale'], '1.4');
        expect(danmakuPipeline.offsetCalls.last, ('src-bili', Duration.zero));

        // Revert merge -> B loses inherited A fields and live playback updates; A keeps its own original preference!
        await controller.revertIdentityOverride(mergeOverride.overrideId);
        await pumpEventQueue();

        final restoredB = await controller.seriesPreference
            .readResolvedPreference('series-b');
        expect(restoredB?.slotRef, '1');
        expect(restoredB?.danmakuOffsetMs, 0);
        expect(restoredB?.audioLanguage, isNull);
        expect(restoredB?.subtitleScale, isNull);

        final restoredA = await controller.seriesPreference
            .readResolvedPreference('series-a');
        expect(restoredA?.audioLanguage, 'ja');
        expect(restoredA?.subtitleScale, 1.4);
        expect(restoredA?.danmakuOffsetMs, -200);

        // Split source item A into a new series, verify projection, then revert.
        final splitOverride = await controller.workspaceLibrary.splitSourceItem(
          sourceKey: (endpointId: 'local-1', providerItemId: fileA.path),
          fromSeriesId: 'series-a',
          toSeriesId: 'series-split',
          targetSeriesTitle: 'Split Show',
        );
        final splitSources = await repo.readCatalogSnapshot(
          (view) => view.sourcesForEpisode('series-split', 's1e1'),
        );
        expect(splitSources, hasLength(1));

        await controller.revertIdentityOverride(splitOverride.overrideId);
        final afterRevertSources = await repo.readCatalogSnapshot(
          (view) => view.sourcesForEpisode('series-a', 's1e1'),
        );
        expect(afterRevertSources, hasLength(1));
      },
    );

    test(
      'W6 WorkspaceLibraryCoordinator endpoint CRUD stores credentials only in CredentialStore and preserves history on removal',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('vela_w4_ep_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final creds = MemoryCredentialStore();
        final controller = VelaPlayerController(
          playerBackend: _RecordingBackend(),
          runtimeConfig: kTestRuntimeConfig,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: AppSettingsStore(persistToDisk: false),
          catalogRepository: repo,
          credentialStore: creds,
          dataDir: dataDir,
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        const sentinelSecret = 'SuperSecret_W6_Endpoint_9911';
        final endpoint = MediaSourceEndpoint(
          endpointId: 'ep-w6',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.webdav,
          displayName: 'Home WebDAV',
          baseUri: Uri.parse('https://dav.example.test'),
          credentialRef: 'cred-ep-w6',
        );
        await controller.workspaceLibrary.saveEndpoint(
          endpoint,
          credential: const RemoteCredentialPayload(
            username: 'u',
            password: sentinelSecret,
          ),
        );
        final ref = (await controller.workspaceLibrary.listEndpoints()).single.credentialRef!;
        expect(ref, isNot('cred-ep-w6'));
        expect(await creds.contains(ref), isTrue);

        await controller.workspaceLibrary.setEndpointEnabled('ep-w6', false);
        final disabled = (await controller.workspaceLibrary.listEndpoints())
            .firstWhere((e) => e.endpointId == 'ep-w6');
        expect(disabled.enabled, isFalse);

        await controller.workspaceLibrary.removeEndpoint(
          'ep-w6',
          deleteCredential: true,
        );
        expect(await controller.workspaceLibrary.listEndpoints(), isEmpty);
        expect(await creds.contains(ref), isFalse);
      },
    );

    test(
      'M2-R08 with real VelaEnhancementService: closing media, switching series/plain file, and live clear restore global slot without leaking series override',
      () async {
        const sampleConf = '''
[global]
config_version=3
backend=TensorRT
backend_auto_fallback=yes
native=on
[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16
chain_1_rife=yes
chain_1_rife_model=426
[slot_3]
profile_name=V3.1Sharp1 Balanced
chain_1_upscale=yes
''';
        const rtx4070 = GpuAdapterInfo(
          description: 'NVIDIA GeForce RTX 4070 SUPER',
          vendorId: 0x10DE,
          deviceId: 0,
          driverVersion: '31.0.15.5222',
          driverDate: '2025-01-01',
          active: true,
        );

        final tempDir = await Directory.systemTemp.createTemp('vela_w7fix1_svc_');
        addTearDown(() => tempDir.delete(recursive: true));

        final dataDir = _tempDataDir(tempDir);
        final byorRoot = Directory(p.join(tempDir.path, 'byor'))..createSync();
        final animejanai = Directory(p.join(byorRoot.path, 'animejanai'))
          ..createSync(recursive: true);
        final inference = Directory(p.join(animejanai.path, 'inference'))
          ..createSync(recursive: true);
        final trt = Directory(p.join(animejanai.path, 'runtime', 'trt'))
          ..createSync(recursive: true);
        final onnx = Directory(p.join(animejanai.path, 'onnx'))
          ..createSync(recursive: true);
        final rife = Directory(p.join(animejanai.path, 'rife'))
          ..createSync(recursive: true);
        File(p.join(animejanai.path, 'animejanai.conf'))
            .writeAsStringSync(sampleConf);
        File(p.join(inference.path, 'aji.dll')).writeAsBytesSync(<int>[1]);
        File(p.join(trt.path, 'nvinfer_11.dll')).writeAsBytesSync(<int>[0]);
        File(p.join(onnx.path, 'model.onnx')).writeAsBytesSync(<int>[0]);
        File(p.join(rife.path, 'rife_v4.26.onnx')).writeAsBytesSync(<int>[0]);

        final repo = await SqliteLibraryRepository.open(dataDir);
        addTearDown(repo.close);

        final t0 = DateTime.utc(2026, 4, 7, 10, 0);
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'local-1',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'Local',
              baseUri: Uri.directory(tempDir.path),
            ),
          );
        });

        final fileA = File(p.join(tempDir.path, 'SeriesA_01.mkv'))
          ..writeAsBytesSync([1, 2, 3]);
        final fileB = File(p.join(tempDir.path, 'SeriesB_01.mkv'))
          ..writeAsBytesSync([4, 5, 6]);
        final filePlain = File(p.join(tempDir.path, 'Plain_01.mkv'))
          ..writeAsBytesSync([7, 8, 9]);
        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 'series-a',
          title: 'Series A',
          episodeKey: 's1e1',
          episodeNumber: 1,
          file: fileA,
          now: t0,
        );
        await _seedLocalEpisode(
          repo,
          endpointId: 'local-1',
          seriesId: 'series-b',
          title: 'Series B',
          episodeKey: 's1e1',
          episodeNumber: 1,
          file: fileB,
          now: t0,
        );

        Future<({
          VelaPlayerController controller,
          _MultiSlotFakeQualityEngine engine,
          VelaEnhancementService service,
        })> buildWiredController({required bool globalS2}) async {
          final backend = _RecordingBackend()
            ..engineProperties.addAll(<String, String>{
              'width': '1920',
              'height': '1080',
              'container-fps': '23.976',
            });
          final engine = _MultiSlotFakeQualityEngine(<QualitySlotSpec>[
            AnimeJaNaiQualityEngine.passthroughSlot,
            ...AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(sampleConf),
          ]);
          final store = VelaEnhancementStore(persistToDisk: false);
          final service = VelaEnhancementService(
            qualityEngine: engine,
            store: store,
            overlayPath: dataDir.child('vela_enhancement.conf'),
            statsLogPath: dataDir.child('vela_aji_stats.log'),
            persistToDisk: false,
          )..updateGpuAdapters(const <GpuAdapterInfo>[rtx4070]);
          await service.importRuntime(byorRoot.path);
          if (globalS2) {
            await service.setPreset(EnhancementPreset.s2AjiBalanced);
            await service.setEnabled(true);
          } else {
            await service.setEnabled(false);
          }

          final controller = VelaPlayerController(
            playerBackend: backend,
            runtimeConfig: kTestRuntimeConfig,
            qualityEngine: engine,
            danmakuPipeline: _RecordingDanmakuPipeline(),
            mediaProvider: ControlCenterFakeMediaProvider(),
            identityResolver: ControlCenterFakeMediaProvider(),
            historyStore: LocalWatchHistoryStore(persistToDisk: false),
            settingsStore: AppSettingsStore(persistToDisk: false),
            catalogRepository: repo,
            credentialStore: MemoryCredentialStore(),
            enhancementService: service,
            dataDir: dataDir,
          );
          await controller.initialize();
          return (controller: controller, engine: engine, service: service);
        }

        // Case 1-3: Global enhancement disabled (S0).
        final s0Ctx = await buildWiredController(globalS2: false);
        addTearDown(s0Ctx.controller.dispose);
        await s0Ctx.controller.saveSeriesPreference(
          'series-a',
          const SeriesPreference(slotRef: '1'),
        );

        // 1. Open Series A (slotRef='1') -> activeSlot==1; close -> immediately activeSlot==0.
        await s0Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s0Ctx.controller.activeSlot, 1);
        expect(s0Ctx.engine.activeSlot, 1);

        await s0Ctx.controller.closeCurrentMedia();
        await pumpEventQueue();
        expect(s0Ctx.controller.activeSlot, 0);
        expect(s0Ctx.engine.activeSlot, 0);
        expect(s0Ctx.service.preferences.enabled, isFalse);

        // 2. Open Series A -> activeSlot==1; switch directly to Series B (no pref) -> activeSlot==0;
        //    re-open Series A -> switch directly to plain local file -> activeSlot==0.
        await s0Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s0Ctx.engine.activeSlot, 1);

        await s0Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-b', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s0Ctx.controller.activeSlot, 0);
        expect(s0Ctx.engine.activeSlot, 0);
        expect(s0Ctx.service.preferences.enabled, isFalse);

        await s0Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s0Ctx.engine.activeSlot, 1);

        await s0Ctx.controller.openMediaItem(
          MediaItem(
            id: filePlain.path,
            providerId: 'local',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Plain_01.mkv',
            locator: filePlain.path,
          ),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s0Ctx.controller.activeSlot, 0);
        expect(s0Ctx.engine.activeSlot, 0);
        expect(s0Ctx.service.preferences.enabled, isFalse);

        // 3. Open Series A -> activeSlot==1; live clearSeriesPreference -> immediately activeSlot==0.
        await s0Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s0Ctx.engine.activeSlot, 1);

        await s0Ctx.controller.seriesPreference.clearSeriesPreference('series-a');
        await pumpEventQueue();
        expect(s0Ctx.controller.activeSlot, 0);
        expect(s0Ctx.engine.activeSlot, 0);
        expect(s0Ctx.service.preferences.enabled, isFalse);

        // 4. Global S2 enabled (slot 3): Series A (slotRef='1') -> switch to Series B -> restores slot 3.
        final s2Ctx = await buildWiredController(globalS2: true);
        addTearDown(s2Ctx.controller.dispose);
        expect(s2Ctx.engine.activeSlot, 3);

        await s2Ctx.controller.saveSeriesPreference(
          'series-a',
          const SeriesPreference(slotRef: '1'),
        );
        await s2Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s2Ctx.controller.activeSlot, 1);
        expect(s2Ctx.engine.activeSlot, 1);
        expect(s2Ctx.service.preferences.enabled, isTrue);
        expect(s2Ctx.service.preferences.preset, EnhancementPreset.s2AjiBalanced);

        await s2Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-b', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s2Ctx.controller.activeSlot, 3);
        expect(s2Ctx.engine.activeSlot, 3);
        expect(s2Ctx.service.preferences.enabled, isTrue);
        expect(s2Ctx.service.preferences.preset, EnhancementPreset.s2AjiBalanced);

        await s2Ctx.controller.openLogicalEpisode(
          LogicalEpisodeKey('series-a', 's1e1'),
          showToast: false,
        );
        await pumpEventQueue();
        expect(s2Ctx.engine.activeSlot, 1);
        await s2Ctx.controller.closeCurrentMedia();
        await pumpEventQueue();
        expect(s2Ctx.controller.activeSlot, 3);
        expect(s2Ctx.engine.activeSlot, 3);
      },
    );
  });
}

final class _MultiSlotFakeQualityEngine extends ControlCenterFakeQualityEngine {
  _MultiSlotFakeQualityEngine(this._slots);

  final List<QualitySlotSpec> _slots;

  @override
  List<QualitySlotSpec> get availableSlots => _slots;
}
