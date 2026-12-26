import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _ProofGate extends Fake implements LibraryCatalogRepository {
  _ProofGate(this.repo);
  final SqliteLibraryRepository repo;
  final reading = Completer<void>();
  final release = Completer<void>();
  bool hold = false;

  @override
  Future<T> readCatalogSnapshot<T>(
    Future<T> Function(LibraryCatalogSnapshot) read,
  ) async {
    if (hold) {
      hold = false;
      reading.complete();
      await release.future;
    }
    return repo.readCatalogSnapshot(read);
  }

  @override
  Future<T> catalogTransaction<T>(
    Future<T> Function(LibraryCatalogTransaction) write,
  ) => repo.catalogTransaction(write);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in ['home', 'newer selection', 'resume']) {
    test('local proof - $scenario', () async {
      final dir = await Directory.systemTemp.createTemp('vela-proof-');
      addTearDown(() => dir.delete(recursive: true));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
      final repo = await SqliteLibraryRepository.open(data);
      addTearDown(repo.close);
      final gate = _ProofGate(repo);
      final now = DateTime.utc(2026);
      await repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local',
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: 'Local',
            baseUri: Uri.directory(dir.path),
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'series',
            displayTitle: 'Show',
            createdAt: now,
            updatedAt: now,
          ),
        );
        for (final n in [1, 2]) {
          final path = p.join(dir.path, 'show_$n.mkv');
          File(path).writeAsBytesSync([1, 2, 3]);
          final ref = SourceItemRef(
            endpointId: 'local',
            providerItemId: path,
            kind: MediaSourceKind.localFile,
            locator: path,
            seriesCanonicalId: 'series',
            episodeKey: 's1e$n',
          );
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: 'local',
              scanSessionId: 'scan-$n',
              items: [
                (
                  item: ref,
                  facts: SourceItemFacts(
                    sourceKey: ref.key,
                    availability: SourceItemAvailability.available,
                    directPlay: true,
                  ),
                  metadata: EpisodeMetadataPatch(
                    seriesCanonicalId: 'series',
                    episodeKey: 's1e$n',
                    title: 'Episode $n',
                    seasonNumber: 1,
                    episodeNumber: n,
                    durationMs: 1000000,
                  ),
                ),
              ],
            ),
          );
        }
      });
      final backend = MultiSourceTestBackend();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        settingsStore: AppSettingsStore(persistToDisk: false),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        dataDir: data,
        credentialStore: MemoryCredentialStore(),
        catalogRepository: gate,
      );
      addTearDown(player.dispose);
      await player.initialize();
      await player.workspaceLibrary.loadRecentOpens();
      gate.hold = true;
      final a = player.openLogicalEpisode(
        LogicalEpisodeKey('series', 's1e1'),
        startPositionMs: 74000,
        showToast: false,
      );
      await gate.reading.future;
      if (scenario == 'home') await player.closeCurrentMedia();
      if (scenario == 'newer selection') {
        final b = await player.openLogicalEpisode(
          LogicalEpisodeKey('series', 's1e2'),
          showToast: false,
        );
        expect(b.outcome, MultiSourcePlaybackOutcome.playing);
      }
      gate.release.complete();
      final result = await a;
      final requests = backend.openRequests;
      if (scenario == 'resume') {
        expect(result.outcome, MultiSourcePlaybackOutcome.playing);
        expect(requests.single.startPosition, const Duration(seconds: 74));
      } else {
        expect(
          requests.map((r) => p.basename(r.uri)),
          scenario == 'home' ? isEmpty : ['show_2.mkv'],
        );
        expect(result.outcome, MultiSourcePlaybackOutcome.cancelled);
        if (scenario == 'home') {
          expect(player.mediaVisible, isFalse);
          await player.openLogicalEpisode(
            LogicalEpisodeKey('series', 's1e2'),
            showToast: false,
          );
        }
        expect(requests.single.startPosition, Duration.zero);
      }
      await player.closeCurrentMedia();
    });
  }
}
