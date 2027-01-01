import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart' show PlaybackConnectionFailure;
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/index.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _Adapter extends Fake implements RemoteMediaSourceAdapter {
  _Adapter(this.endpoint, this.preflight, {this.beforeReply});
  final void Function() preflight;
  final Future<void> Function()? beforeReply;
  @override
  final MediaSourceEndpoint endpoint;
  @override
  Future<MediaOpenRequest> resolveSource(SourceItemRef ref) async {
    if (beforeReply case final wait?) await wait();
    preflight();
    return MediaOpenRequest(uri: 'https://fixture.invalid/play/${ref.providerItemId}');
  }
}

class _BookmarkTemp extends Fake implements File {
  _BookmarkTemp(this.file, this.order);
  final File file;
  final List<String> order;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<File> writeAsString(String contents, {
    FileMode mode = FileMode.write, Encoding encoding = utf8, bool flush = false,
  }) async {
    await file.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
    return this;
  }

  @override
  Future<File> rename(String newPath) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    final saved = await file.rename(newPath);
    order.add('rename');
    return saved;
  }
}

class _BookmarkHost extends ControlCenterFakeSurfaceHost {
  final order = <String>[];
  @override
  Future<void> closeWindow() async {
    order.add('host');
  }
}

class _ClosingBackend extends ControlCenterFakePlayerBackend {
  _ClosingBackend(this.backend, this.host, [this.onStop]);
  final Future<void> Function()? onStop;
  @override
  Future<void> stop() => onStop?.call() ?? super.stop();
  final MultiSourceTestBackend backend;
  final _BookmarkHost host;
  @override
  NativeVideoSurfaceHost get surfaceHost => host;
  @override
  PlaybackState get currentState => backend.currentState;
  @override
  Stream<PlaybackState> get stateStream => backend.stateStream;
  @override
  Future<void> open(MediaOpenRequest request) => backend.open(request);
  @override
  Future<void> dispose() async {
    await backend.dispose();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final episode = LogicalEpisodeKey('show', 's02e04');
  final now = DateTime.utc(2026, 1, 1, 12);
  final prior = now.subtract(const Duration(minutes: 10));

  test('failed atomic replacement preserves the last durable library bookmark and can recover', () async {
    final root = await Directory.systemTemp.createTemp('vela-bookmark-io-');
    addTearDown(() => root.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    WorkspaceLibraryCoordinator open() {
      final library = WorkspaceLibraryCoordinator(dataDir: data);
      addTearDown(library.dispose);
      return library;
    }
    final first = open();
    await first.recordOpened(episode, prior, positionMs: 600000);
    final blocked = Directory(data.child('recent_opens.json.tmp'))..createSync();
    await expectLater(first.recordOpened(episode, now, positionMs: 601000), throwsA(isA<FileSystemException>()));
    expect((await first.lastOpened(episode))?.toUtc(), prior);
    expect((await open().lastOpened(episode))?.toUtc(), prior);
    blocked.deleteSync();
    await first.recordOpened(episode, now, positionMs: 601000);
    expect((await open().lastOpened(episode))?.toUtc(), now);
  });

  for (final protocol in [MediaSourceProtocol.localDirectory, MediaSourceProtocol.emby,
      MediaSourceProtocol.jellyfin, MediaSourceProtocol.webdav]) {
    for (final (scenario, expected) in [
      if (protocol != MediaSourceProtocol.localDirectory) ...[
        ('preflight unsupported', 600000), ('preflight silent', 600000), ('preflight from zero', 600000),
        ('preflight authentication', 600000), ('preflight forbidden', 600000),
        ('preflight redirect', 600000), ('preflight not found', 600000),
      ],
      if (protocol == MediaSourceProtocol.emby) ...[
        ('superseded preflight', 600000), ('reentrant preflight', 600000),
        for (final exit in ['close', 'update', 'sleep release'])
          for (final phase in ['rejection', 'success', 'stop']) ('shutdown $exit during $phase', 600000),
      ],
      ('no selected track', 600000), ('interrupted', 600000), ('no output eof', 600000),
      if (protocol != MediaSourceProtocol.localDirectory) ...[('server original', 600000), ('server replacement', 0)],
      ('qualified', 640000), ('different revision', 0), ('zero revision', 0), ('restart', 0), ('disabled', 0), ('missing', 0), ('denied', 0),
      if (protocol == MediaSourceProtocol.localDirectory) ('offline', 0),
      ('removed', 0), ('early seek', 301000), ('early rejected', 600000),
      if (protocol == MediaSourceProtocol.localDirectory) ...[
        ('window reentry', 601000),
        ('replacement', 0), ('unscanned replacement', 0), ('original', 600000),
      ],
      ('rewind', 600000), ('seek', 300000), ('rejected', 600000),
      ('natural', 601000), ('cancel', 600000), ('clock only', 600000), ('no echo', 600000),
      ('switch cancel', 600000), ('switch error', 600000), ('switch played', 2000), ('switch late error', 2000),
    ]) {
      test('${protocol.name} retains correct source and bookmark on $scenario', () async {
        final root = await Directory.systemTemp.createTemp('vela-library-output-');
        addTearDown(() => root.delete(recursive: true));
        final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
        final repo = await SqliteLibraryRepository.open(data);
        addTearDown(repo.close);
        final local = protocol == MediaSourceProtocol.localDirectory;
        final endpoint = MediaSourceEndpoint(
          endpointId: 'source',
          kind: local ? MediaSourceKind.localFile : MediaSourceKind.privateCloud,
          protocol: protocol,
          displayName: 'Source',
          credentialRef: local ? null : 'test-reference',
          baseUri: local ? Uri.directory(root.path) : Uri.parse('https://fixture.invalid'),
        );
        final file = File(p.join(root.path, 'S02E04.mkv'))..writeAsBytesSync([1, 2, 3]);
        final source = SourceItemRef(
          endpointId: 'source',
          providerItemId: local ? file.path : '4',
          kind: endpoint.kind,
          locator: local ? file.path : 'https://fixture.invalid/4',
          seriesCanonicalId: 'show',
          episodeKey: episode.episodeKey,
        );
        final switching = scenario.startsWith('switch');
        final removed = const {'removed', 'disabled', 'missing', 'denied', 'offline'}.contains(scenario);
        final replaced = scenario.endsWith('replacement');
        final revision = replaced || scenario.endsWith('original');
        SourceItemFacts scanned() => SourceItemFacts(sourceKey: source.key,
            fileSizeBytes: file.lengthSync(), modifiedAt: file.lastModifiedSync().toUtc(),
            etag: local ? null : 'cut-${file.lengthSync()}',
            availability: SourceItemAvailability.available, directPlay: true);
        final observed = scanned();
        final other = File(p.join(root.path, 'B S02E04.mkv'))..writeAsBytesSync([4, 5, 6]);
        final alternate = SourceItemRef(
          endpointId: removed ? 'second' : 'source', providerItemId: local ? other.path : '5', kind: endpoint.kind,
          locator: local ? other.path : 'https://fixture.invalid/5',
          seriesCanonicalId: 'show', episodeKey: episode.episodeKey,
        );
        final played = scenario == 'switch played' || scenario == 'switch late error' ? alternate : source;
        final unconfirmed = const {'no selected track', 'interrupted', 'no output eof'}.contains(scenario) ||
            scenario == 'early rejected' || scenario == 'cancel' || scenario == 'clock only' ||
            scenario == 'switch cancel' || scenario == 'switch error';
        Future<void> scan(LibraryCatalogTransaction tx, SourceItemRef item, SourceItemFacts facts) =>
            tx.applyScanBatch(LibraryScanBatch(endpointId: item.endpointId, scanSessionId: 'scan', items: [
              (item: item, facts: facts, metadata: EpisodeMetadataPatch(seriesCanonicalId: 'show',
                  episodeKey: episode.episodeKey, title: 'Show 04', seasonNumber: 2, episodeNumber: 4, durationMs: 1800000)),
            ]));
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(endpoint);
          await tx.putSeries(LibrarySeriesRecord(
            canonicalId: 'show', displayTitle: 'Show', createdAt: prior, updatedAt: prior,
          ));
          await tx.applyScanBatch(LibraryScanBatch(endpointId: 'source', scanSessionId: 'test', items: [
            for (final item in [source, if (switching || scenario == 'qualified') alternate]) (
            item: item,
            facts: SourceItemFacts(sourceKey: item.key,
                availability: SourceItemAvailability.available, directPlay: true),
            metadata: EpisodeMetadataPatch(seriesCanonicalId: 'show', episodeKey: episode.episodeKey,
                title: 'Show 04', seasonNumber: 2, episodeNumber: 4, durationMs: 1800000),
          )]));
          if (removed) {
            await tx.putEndpoint(MediaSourceEndpoint(
              endpointId: 'second', kind: endpoint.kind, protocol: protocol, displayName: 'B',
              credentialRef: endpoint.credentialRef, baseUri: endpoint.baseUri,
            ));
            await scan(tx, alternate, SourceItemFacts(sourceKey: alternate.key,
                availability: SourceItemAvailability.available, directPlay: true));
          }
          if (revision) await scan(tx, source, observed);
          await tx.commitProgress(ProgressCommit(episode: episode, positionMs: 600000, durationMs: 1800000,
              watchedMs: 46000, revision: 1, updatedAt: prior));
        });
        final backend = MultiSourceTestBackend()..defaultDuration = const Duration(minutes: 30);
        final reentrant = scenario == 'reentrant preflight';
        final superseded = scenario == 'superseded preflight' || reentrant;
        final shutdown = scenario.startsWith('shutdown ');
        final holdCheck = shutdown && !scenario.endsWith('stop');
        final host = scenario == 'window reentry' || superseded || shutdown ? _BookmarkHost() : null;
        final closing = Completer<void>(), release = Completer<void>();
        Future<void> holdStop() async {
          if (!closing.isCompleted) closing.complete();
          await release.future;
        }
        final failure = switch (scenario) {
          'preflight unsupported' || 'preflight silent' || 'preflight from zero' => ConnectionStatus.unsupported,
          'superseded preflight' || 'reentrant preflight' => ConnectionStatus.unsupported,
          'preflight authentication' => ConnectionStatus.authFailed,
          'preflight forbidden' => ConnectionStatus.forbidden,
          'preflight redirect' => ConnectionStatus.redirectedCrossOrigin,
          'preflight not found' => ConnectionStatus.notFound,
          _ => null,
        };
        var checks = 0;
        var elapsed = 0;
        final player = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: host == null ? backend : _ClosingBackend(
              backend, host, superseded || (shutdown && !holdCheck) ? holdStop : null),
          qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          settingsStore: AppSettingsStore(persistToDisk: false),
          historyStore: LocalWatchHistoryStore(repository: repo),
          mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: ControlCenterFakeMediaProvider(),
          dataDir: data, catalogRepository: repo, credentialStore: MemoryCredentialStore(),
          remoteAdapterFactory: (ep, _) => _Adapter(ep, () {
            checks++;
            if (shutdown && !scenario.endsWith('success')) {
              throw PlaybackConnectionFailure(ConnectionReport(status: ConnectionStatus.unsupported));
            }
            if (failure != null) throw PlaybackConnectionFailure(ConnectionReport(status: failure));
          }, beforeReply: holdCheck ? holdStop : null),
          watchElapsedMs: () => elapsed, nowUtc: () => now,
        );
        addTearDown(player.dispose);
        await player.initialize();
        await player.workspaceLibrary.recordOpened(episode, prior, positionMs: scenario == 'zero revision' ? 0 : 600000,
            durationMs: 1800000, revision: 1, source: source.key, sourceFacts: revision ? observed : null);
        if (shutdown) {
          final previous = player.activeToast;
          final opening = player.openLogicalEpisode(episode);
          await Future.any([closing.future, opening]);
          expect(closing.isCompleted, isTrue);
          // Exercise the accepted release, never request actual sleep or an installer.
          Future<void> begin() => scenario.startsWith('shutdown close') ? player.closeWindow()
              : scenario.startsWith('shutdown update') ? player.shutdownForUpdate()
              : player.streamPlaybackSession.shutdown.releaseForSleep();
          late final Future<void> done;
          try {
            done = begin();
            expect(begin(), same(done));
          } finally {
            release.complete();
          }
          final result = await opening;
          await done;
          expect(checks, 1);
          expect(host!.order, scenario.startsWith('shutdown close') ? ['host'] : isEmpty);
          expect(backend.openRequests, isEmpty);
          expect(player.activeToast, same(previous));
          expect(result.outcome, MultiSourcePlaybackOutcome.cancelled);
          final cold = WorkspaceLibraryCoordinator(catalogRepository: repo, dataDir: data, nowUtc: () => now);
          addTearDown(cold.dispose);
          expect((await cold.resolveLegacyLocalResumeSource(episode))?.positionMs, expected);
          return;
        }
        if (failure != null) {
          final silent = scenario == 'preflight silent';
          final fromZero = scenario == 'preflight from zero';
          final previous = player.activeToast;
          Future<MultiSourcePlaybackResult>? replacement;
          Future<MultiSourcePlaybackResult> selectMissing() =>
              player.openLogicalEpisode(LogicalEpisodeKey('show', 's02e99'));
          if (reentrant) {
            await player.playbackQueueCoordinator.setLocalPlaylist([file.path], file.path);
            expect(player.queueListenable.value.entries, isNotEmpty);
            void onEmpty() {
              if (player.queueListenable.value.entries.isNotEmpty) return;
              player.queueListenable.removeListener(onEmpty);
              replacement = selectMissing();
            }
            player.queueListenable.addListener(onEmpty);
          }
          final opening = player.openLogicalEpisode(episode,
              startPositionMs: fromZero ? 0 : null, showToast: !silent);
          if (superseded) {
            final int? notice;
            try {
              await closing.future;
              final newer = await (reentrant ? replacement! : selectMissing());
              expect(newer.outcome, MultiSourcePlaybackOutcome.unavailable);
              expect(player.activeToast?.title, newer.message);
              notice = player.activeToast?.id;
              expect(notice, isNotNull);
            } finally {
              release.complete();
            }
            final old = await opening;
            expect(player.activeToast?.id, notice);
            expect(old.outcome, MultiSourcePlaybackOutcome.cancelled);
            expect(checks, 1);
            expect(backend.openRequests, isEmpty);
            expect((await player.workspaceLibrary.resolveLegacyLocalResumeSource(episode))?.positionMs, expected);
            return;
          }
          final result = await opening;
          expect(checks, 1);
          expect(result.outcome, MultiSourcePlaybackOutcome.failed);
          expect(result.connectionStatus, failure);
          expect(backend.openRequests, isEmpty);
          if (silent) {
            expect(player.activeToast, same(previous));
          } else {
            expect(player.activeToast?.title, '无法播放');
            expect(player.activeToast?.subtitle, result.message);
            expect(player.activeToast?.kind.name, 'error');
          }
          final db = await SqliteLibraryRepository.open(data);
          addTearDown(db.close);
          final cold = WorkspaceLibraryCoordinator(catalogRepository: db, dataDir: data, nowUtc: () => now);
          addTearDown(cold.dispose);
          final proof = await cold.resolveLegacyLocalResumeSource(episode);
          expect(proof?.sourceKey, source.key);
          expect(proof?.positionMs, expected);
          expect((await cold.lastOpened(episode))?.toUtc(), prior);
          final row = (await cold.episodesForResolvedSeries('show')).single;
          expect((row.lastPositionMs, row.watchedMs, row.revision), (expected, 46000, 1));
          final recoverable = !fromZero && protocol != MediaSourceProtocol.webdav &&
              failure == ConnectionStatus.unsupported;
          expect(result.message, recoverable ? '原版本无法续播，请重选片源' : failure.safeMessage);
          return;
        }
        if (scenario.endsWith(' revision')) {
          // A different cut committed to SQLite while replacement of the
          // optional projection failed, then its endpoint was removed.
          await repo.catalogTransaction((tx) => tx.commitProgress(ProgressCommit(
            episode: episode, positionMs: 120000, durationMs: 1800000,
            watchedMs: 64000, revision: 2, updatedAt: now,
          )));
          final cold = WorkspaceLibraryCoordinator(catalogRepository: repo, dataDir: data);
          addTearDown(cold.dispose);
          expect((await cold.resolveLegacyLocalResumeSource(episode))?.positionMs, isNull);
          expect((await player.openLogicalEpisode(episode)).succeeded, isFalse);
          expect(backend.openRequests, isEmpty);
          return;
        }
        if (scenario == 'restart') {
          expect((await player.openLogicalEpisode(episode, startPositionMs: 0)).succeeded, isTrue);
          expect(backend.openRequests.single.startPosition, Duration.zero);
          return;
        }
        if (removed || replaced) {
          if (replaced) file.writeAsBytesSync([8, 9, 10, 11]);
          await repo.catalogTransaction((tx) async {
            if (scenario == 'removed') await tx.removeEndpoint('source');
            if (scenario == 'disabled') {
              await tx.putEndpoint(MediaSourceEndpoint(endpointId: endpoint.endpointId, kind: endpoint.kind,
                  protocol: protocol, displayName: 'disabled A', baseUri: endpoint.baseUri,
                  credentialRef: endpoint.credentialRef, enabled: false));
            }
            if (scenario == 'missing' || scenario == 'denied') {
              await scan(tx, source, SourceItemFacts(sourceKey: source.key, directPlay: scenario != 'denied',
                  availability: scenario == 'missing' ? SourceItemAvailability.missing : SourceItemAvailability.available));
            }
            if (scenario == 'offline') file.deleteSync();
            if (replaced && scenario != 'unscanned replacement') await scan(tx, source, scanned());
          });
          final cold = WorkspaceLibraryCoordinator(catalogRepository: repo, dataDir: data, nowUtc: () => now);
          addTearDown(cold.dispose);
          final attempted = await player.openLogicalEpisode(episode, showToast: false);
          expect(backend.openRequests, isEmpty, reason: 'Do not resume a replacement at the old clock');
          expect(attempted.succeeded, isFalse);
          if (scenario != 'unscanned replacement') {
            if (scenario == 'removed' || replaced) {
              expect(await cold.resolveLegacyLocalResumeSource(episode), isNull);
            } else {
              expect((await cold.resolveLegacyLocalResumeSource(episode))?.sourceKey, source.key);
            }
            final chosen = removed ? alternate : source;
            final manual = await player.openLogicalEpisode(episode, preferredSource: chosen, lockSource: true);
            expect(manual.activeSource?.key, chosen.key);
            expect(backend.openRequests.single.startPosition, Duration.zero);
            if (scenario == 'offline') {
              file.writeAsBytesSync([1, 2, 3]);
              final retried = await player.openLogicalEpisode(episode, preferredSource: source, lockSource: true);
              expect(retried.activeSource?.key, source.key);
            }
          }
          return;
        }
        final result = await player.openLogicalEpisode(episode, showToast: false,
            preferredSource: switching ? alternate : null, lockSource: switching);
        expect(result.activeSource?.key, switching ? alternate.key : source.key);
        expect(backend.openRequests.single.startPosition.inSeconds, switching ? 0 : 595);
        void emit(int seconds) {
          backend.emitState(backend.currentState.copyWith(
            position: Duration(seconds: seconds),
            tracks: scenario == 'clock only' ? const [] : const [
              TrackInfo(id: '1', type: TrackType.video, isSelected: true),
            ],
          ));
        }
        if (scenario == 'no selected track') {
          for (final second in [601, 602]) {
            backend.emitState(backend.currentState.copyWith(position: Duration(seconds: second), tracks: const [
              TrackInfo(id: '2', type: TrackType.video, isSelected: false),
              TrackInfo(id: '1', type: TrackType.audio, isSelected: true),
            ]));
          }
        } else if (scenario == 'interrupted' || scenario == 'no output eof') {
          if (scenario == 'interrupted') emit(596);
          backend.emitState(backend.currentState.copyWith(status: PlaybackStatus.completed,
              position: Duration(seconds: scenario == 'interrupted' ? 596 : 1800)));
          expect(player.playbackState.status, PlaybackStatus.error);
        } else if (scenario.startsWith('early')) {
          final rejected = scenario == 'early rejected';
          if (rejected) backend.seekFailure = StateError('seek failed');
          final command = player.seekTo(const Duration(seconds: 300), exact: true);
          emit(300);
          if (rejected) {
            await expectLater(command, throwsStateError);
          } else {
            await command;
          }
          emit(301);
        } else if (scenario == 'switch error') {
          emit(1);
          backend.emitState(backend.currentState.copyWith(status: PlaybackStatus.error, errorMessage: 'failed'));
          backend.emitState(backend.currentState.copyWith(
              status: PlaybackStatus.playing, position: const Duration(seconds: 3)));
        } else if (played == alternate) {
          emit(1);
          emit(2);
          if (scenario == 'switch late error') {
            backend.emitState(backend.currentState.copyWith(status: PlaybackStatus.error, errorMessage: 'interrupted'));
            backend.emitState(backend.currentState.copyWith(
                status: PlaybackStatus.playing, position: const Duration(seconds: 900)));
          }
        } else if (!switching && scenario != 'cancel') {
          emit(596);
        }
        if (host != null) {
          emit(597);
          await player.multiSourcePlayback.drainPendingCommits();
          expect((await player.workspaceLibrary.lastOpened(episode))?.toUtc(), now);
          emit(601);
          final bookmark = File(data.child('recent_opens.json'));
          final gate = _BookmarkTemp(File('${bookmark.path}.tmp'), host.order);
          Object? position(File file) {
            final saved = decodeVersionedJsonEnvelope(file.readAsStringSync(), currentSchemaVersion: 1);
            return (saved.payload!.values.single as Map<String, Object?>)['positionMs'];
          }
          final media = IOOverrides.runZoned(player.closeCurrentMedia, createFile: (path) =>
              path == gate.file.path ? gate : Zone.root.run(() => File(path)));
          Future<void>? window;
          try {
            await Future.any([gate.entered.future, media]);
            expect(gate.entered.isCompleted, isTrue);
            expect(position(bookmark), 600000);
            expect(position(gate.file), expected);
            window = player.closeWindow();
            expect(player.closeWindow(), same(window));
            // Drain runnable close microtasks while the real rename is suspended.
            await Future<void>(() {});
          } finally {
            gate.release.complete();
            await Future.wait([media, ?window]);
          }
          final cold = WorkspaceLibraryCoordinator(catalogRepository: repo, dataDir: data, nowUtc: () => now);
          addTearDown(cold.dispose);
          final restored = await cold.resolveLegacyLocalResumeSource(episode);
          expect(restored?.sourceKey, source.key);
          expect(restored?.positionMs, expected);
          expect(host.order, ['rename', 'host']);
          return;
        }
        if (scenario == 'natural') emit(601);
        if (scenario == 'qualified') {
          for (var second = 597; second <= 640; second++) {
            elapsed += 1000;
            emit(second);
          }
        }
        if (scenario == 'seek' || scenario == 'rejected' || scenario == 'no echo') {
          final reject = scenario == 'rejected';
          if (reject) backend.seekFailure = StateError('seek failed');
          final command = player.seekTo(const Duration(seconds: 300), exact: true);
          if (scenario != 'no echo') emit(300);
          if (reject) {
            await expectLater(command, throwsStateError);
            emit(300);
          } else {
            await command;
          }
        }
        if (scenario.contains('error')) {
          await pumpEventQueue();
          expect(backend.openRequests, hasLength(1));
          expect(player.activeToast?.title, '所选版本播放失败，请重新选择来源');
        }
        await player.closeCurrentMedia();
        final library = player.workspaceLibrary;
        final proof = await library.resolveLegacyLocalResumeSource(episode);
        expect(proof?.sourceKey, played.key);
        expect(proof?.positionMs, expected);
        if (unconfirmed) {
          expect((await library.lastOpened(episode))?.toUtc(), prior);
        }
        final row = (await library.episodesForResolvedSeries('show')).single;
        if (scenario == 'qualified') {
          expect(row.revision, greaterThan(1));
          expect(row.lastPositionMs, expected);
        } else {
          expect(row.revision, 1);
          expect(row.lastPositionMs, 600000);
          expect(row.watchedMs, 46000);
        }
        final db = await SqliteLibraryRepository.open(data);
        addTearDown(db.close);
        final reopened = WorkspaceLibraryCoordinator(catalogRepository: db, dataDir: data, nowUtc: () => now);
        addTearDown(reopened.dispose);
        final restored = await reopened.resolveLegacyLocalResumeSource(episode);
        expect(restored?.sourceKey, played.key);
        expect(restored?.positionMs, expected);
        expect((await reopened.lastOpened(episode))?.toUtc(),
            unconfirmed ? prior : now);
      });
    }
  }
}
