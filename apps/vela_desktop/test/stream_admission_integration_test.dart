import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/multi_source_playback_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play/index.dart' show PlaybackReportFlushSummary;
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

final class _TestClock {
  int nowMs = 0;

  int call() => nowMs;
}

final class _OpenRecord {
  _OpenRecord({
    required this.episode,
    required this.source,
    required this.request,
    required this.startPositionMs,
    required this.generation,
    required this.queue,
  });

  final LogicalEpisodeKey episode;
  final SourceItemRef source;
  final MediaOpenRequest request;
  final int startPositionMs;
  final int generation;
  final PlaybackQueue queue;
}

final class _PartitionWriteRecord {
  _PartitionWriteRecord(this.identity, this.write);

  final StreamIdentity identity;
  final StreamPartitionWrite write;
}

typedef _SourceSpec = ({
  String endpointId,
  String providerItemId,
  String filename,
});

class _Reporter extends Fake implements PlaybackReporter {}

class _FlushLibrary extends WorkspaceLibraryCoordinator {
  _FlushLibrary(_Fixture f) : super(catalogRepository: f.repo, dataDir: f.dataDir);
  final entered = Completer<void>();
  final release = Completer<void>();
  int calls = 0;

  @override
  Future<PlaybackReporter?> reporterForEndpointId(String endpointId) async => _Reporter();

  @override
  Future<PlaybackReportFlushSummary?> flushPendingReports({String? endpointId}) async {
    if (endpointId == null) {
      calls++;
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    return null;
  }
}

final class _Fixture {
  _Fixture._();

  late Directory tempDir;
  late VelaDataDir dataDir;
  late SqliteLibraryRepository repo;
  late WorkspaceLibraryCoordinator library;
  late MultiSourceTestBackend backend;
  late MultiSourcePlaybackCoordinator coordinator;
  late String seriesId;
  late String episodeKey;

  final List<_OpenRecord> opens = <_OpenRecord>[];
  final List<_PartitionWriteRecord> writes = <_PartitionWriteRecord>[];
  final List<String> closedSessions = <String>[];
  final Map<SourceItemKey, StreamIdentity> identities =
      <SourceItemKey, StreamIdentity>{};
  final Map<String, StreamPartitionProgress> partitions =
      <String, StreamPartitionProgress>{};
  final Map<String, SourceItemRef> _sources = <String, SourceItemRef>{};
  final Set<String> failingUris = <String>{};
  final _TestClock clock = _TestClock();
  int generation = 0;
  Future<void> Function(int generation, String uri)? beforeReturn;

  static Future<_Fixture> create({
    required List<_SourceSpec> sources,
    String seriesId = 'series-a',
    String episodeKey = 's1e1',
    Map<SourceItemKey, StreamIdentity> identities =
        const <SourceItemKey, StreamIdentity>{},
    Map<String, StreamPartitionProgress> partitions =
        const <String, StreamPartitionProgress>{},
    StreamAdmissionPolicy? policy,
    bool strict = true,
    DateTime Function()? nowUtc,
    Future<void> Function()? beforeWrite,
    WorkspaceLibraryCoordinator Function(_Fixture)? libraryFor,
    List<MediaChapter> chapters = const [],
  }) async {
    final fixture = _Fixture._();
    fixture.seriesId = seriesId;
    fixture.episodeKey = episodeKey;
    fixture.tempDir = await Directory.systemTemp.createTemp(
      'vela_stream_admission_',
    );
    final mediaRoot = Directory(p.join(fixture.tempDir.path, 'media'))
      ..createSync(recursive: true);
    fixture.dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': p.join(fixture.tempDir.path, 'data'),
    });
    fixture.repo = await SqliteLibraryRepository.open(fixture.dataDir);
    final now = DateTime.utc(2026, 12, 17, 10);
    final logical = LogicalEpisodeKey(seriesId, episodeKey);
    await fixture.repo.catalogTransaction((tx) async {
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: seriesId,
          displayTitle: 'Series A',
          createdAt: now,
          updatedAt: now,
        ),
      );
    });
    final endpointIds = <String>{
      for (final spec in sources) spec.endpointId,
    };
    await fixture.repo.catalogTransaction((tx) async {
      for (final endpointId in endpointIds) {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: endpointId,
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: endpointId,
            baseUri: Uri.directory(mediaRoot.path),
          ),
        );
      }
    });
    for (final spec in sources) {
      final file = File(p.join(mediaRoot.path, spec.filename))
        ..writeAsStringSync('fixture-${spec.providerItemId}');
      final ref = SourceItemRef(
        endpointId: spec.endpointId,
        providerItemId: spec.providerItemId,
        kind: MediaSourceKind.localFile,
        locator: file.path,
        seriesCanonicalId: seriesId,
        episodeKey: episodeKey,
      );
      fixture._sources[spec.providerItemId] = ref;
      await fixture.repo.catalogTransaction(
        (tx) => tx.applyScanBatch(
          LibraryScanBatch(
            endpointId: spec.endpointId,
            scanSessionId:
                'scan-${spec.endpointId}-${spec.providerItemId}',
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
                  title: 'Episode 1',
                  seasonNumber: 1,
                  episodeNumber: 1,
                  durationMs: 1440000,
                ),
              ),
            ],
          ),
        ),
      );
      expect(ref.episodeKey, logical.episodeKey);
    }
    fixture.identities.addAll(identities);
    fixture.partitions.addAll(partitions);
    fixture.library = libraryFor?.call(fixture) ?? WorkspaceLibraryCoordinator(
      catalogRepository: fixture.repo,
      dataDir: fixture.dataDir,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
    );
    fixture.backend = MultiSourceTestBackend();
    fixture.coordinator = MultiSourcePlaybackCoordinator(
      workspaceLibrary: fixture.library,
      playerBackend: fixture.backend,
      openWithContext: fixture._openWithContext,
      closeCurrentSession: () async {
        fixture.closedSessions.add('close');
      },
      pushToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      streamAdmissionPolicy: policy,
      chapters: () => chapters,
      resolveStreamIdentity: strict
          ? (episode, source, facts) => fixture.identities[source.key]
          : null,
      readStreamPartition: strict
          ? (identity) async => fixture.partitions[_identityKey(identity)]
          : null,
      writeStreamPartition: strict
          ? (identity, write) async {
              await beforeWrite?.call();
              fixture.writes.add(_PartitionWriteRecord(identity, write));
              fixture.partitions[_identityKey(identity)] = StreamPartitionProgress(
                positionMs: write.positionMs,
                durationMs: write.durationMs,
                watchedMs: write.watchedMs,
                completed: write.completed,
                recommendNext: write.recommendNext,
                lastWatchedAt: write.at,
              );
            }
          : null,
      elapsedMs: fixture.clock.call,
      nowUtc: nowUtc ?? () => DateTime.utc(2026, 12, 17, 12),
    );
    return fixture;
  }

  LogicalEpisodeKey get episode => LogicalEpisodeKey(seriesId, episodeKey);

  SourceItemRef source(String providerItemId) {
    final value = _sources[providerItemId];
    if (value == null) {
      throw StateError('Unknown fixture source $providerItemId');
    }
    return value;
  }

  StreamIdentity identity(
    String providerItemId, {
    String? asset = 'asset-r1',
    String? binding = 'bind-r1',
    String? part,
    StreamTimelineEvidence? timeline,
    bool conflicted = false,
    bool revoked = false,
  }) => StreamIdentity(
    episode: episode,
    sourceKey: source(providerItemId).key,
    assetRevision: asset,
    bindingRevision: binding,
    part: part,
    timeline: timeline,
    conflicted: conflicted,
    revoked: revoked,
  );

  Future<bool> _openWithContext(
    MediaItem item, {
    required PlaybackQueue queue,
    required bool Function() isCurrentOperation,
    required MediaOpenRequest preResolvedRequest,
    required LogicalEpisodeKey logicalEpisode,
    required SourceItemRef sourceRef,
    required int startPositionMs,
    required void Function(int generation) onGenerationAssigned,
    SeriesPreference? preloadedPreference,
    int? preferredSlot,
    bool showToast = true,
    bool suppressFailureUi = true,
  }) async {
    if (!isCurrentOperation()) return false;
    if (failingUris.contains(preResolvedRequest.uri)) return false;
    final next = ++generation;
    onGenerationAssigned(next);
    coordinator.onVerifiedOutput(next);
    if (sourceRef.kind == MediaSourceKind.communityExtension) {
      await beforeReturn?.call(next, preResolvedRequest.uri);
    }
    opens.add(
      _OpenRecord(
        episode: logicalEpisode,
        source: sourceRef,
        request: preResolvedRequest,
        startPositionMs: startPositionMs,
        generation: next,
        queue: queue,
      ),
    );
    return true;
  }

  Future<void> commitGlobalProgress(
    int positionMs,
    int watchedMs, {
    bool eof = false,
  }) async {
    await repo.catalogTransaction(
      (tx) => tx.commitProgress(
        ProgressCommit(
          episode: episode,
          positionMs: positionMs,
          durationMs: 1440000,
          watchedMs: watchedMs,
          revision: 1,
          updatedAt: DateTime.utc(2026, 12, 17, 11),
          eof: eof,
        ),
      ),
    );
  }

  Future<LibraryEpisodeRecord> episodeRow() async {
    final rows = await repo.readCatalogSnapshot(
      (view) => view.episodes(seriesId),
    );
    return rows.singleWhere((row) => row.episodeKey == episodeKey);
  }

  Future<void> playTo(
    int positionMs, {
    int elapsedMs = 10000,
    PlaybackStatus status = PlaybackStatus.playing,
    String? errorMessage,
    Duration duration = const Duration(minutes: 24),
  }) async {
    final last = opens.last;
    clock.nowMs += elapsedMs;
    await coordinator.onPlaybackState(
      last.generation,
      PlaybackState(
        status: status,
        currentUri: last.request.uri,
        position: Duration(milliseconds: positionMs),
        duration: duration,
        errorMessage: errorMessage,
      ),
    );
    await pumpEventQueue();
  }

  Future<void> watchTo30Seconds() async {
    await playTo(0, elapsedMs: 0);
    await playTo(30000, elapsedMs: 30000);
  }

  Future<void> close() async {
    await coordinator.finishActiveSession();
    coordinator.dispose();
    await library.dispose();
    await backend.dispose();
    await repo.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    expect(tempDir.existsSync(), isFalse);
  }
}

String _identityKey(StreamIdentity identity) => <Object?>[
  identity.episode.resolvedSeriesId,
  identity.episode.episodeKey,
  identity.sourceKey.endpointId,
  identity.sourceKey.providerItemId,
  identity.assetRevision,
  identity.bindingRevision,
  identity.part,
  identity.timeline?.fingerprint,
  identity.timeline?.trackId,
  identity.timeline?.trusted,
  identity.timeline?.trackVerified,
  identity.conflicted,
  identity.revoked,
].join('|');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final mode in ['duplicate', 'upgrade', 'next tracker']) {
    test('global report flush on finish: $mode', () async {
      final f = await _Fixture.create(sources: const [], libraryFor: _FlushLibrary.new);
      addTearDown(f.close);
      final library = f.library as _FlushLibrary;
      final session = f.coordinator;
      final source = SourceItemRef(
        endpointId: 'community:demo', providerItemId: 'item', kind: MediaSourceKind.communityExtension,
        locator: 'vela-source://community:demo/item', seriesCanonicalId: f.seriesId, episodeKey: f.episodeKey,
      );
      Future<PlaybackReportEvent> outbox() async =>
          (await f.repo.readCatalogSnapshot((v) => v.pendingPlaybackReports())).single.event;
      Future<void> start() async {
        final opened = await session.openStreamCandidate(
          episode: f.episode, source: source, title: 'Fixture', startPositionMs: 0,
          identity: StreamIdentity(episode: f.episode, sourceKey: source.key,
              assetRevision: 'asset-r1', bindingRevision: 'bind-r1'),
          request: MediaOpenRequest(uri: 'https://fixture.invalid/play'),
          queue: [PlaybackQueueEntry(logicalEpisodeKey: f.episode, item: MediaItem(
            id: source.providerItemId, providerId: source.endpointId,
            kind: source.kind, displayTitle: 'Fixture', locator: source.locator!,
          ))],
        );
        expect(opened.succeeded, isTrue);
        await f.watchTo30Seconds();
        expect(await outbox(), PlaybackReportEvent.playing);
      }

      await start();
      final generation = session.watchGeneration;
      final pending = [session.finishActiveSession(flushRemote: mode != 'upgrade')];
      var returned = 0;
      void join() => pending.add(session.finishActiveSession(flushRemote: true).then<void>((_) { returned++; }));
      try {
        if (mode == 'upgrade') join();
        await Future.any([library.entered.future, pending.last]);
        expect(library.entered.isCompleted, isTrue);
        expect(session.activeLogicalEpisode, isNull);
        if (mode == 'duplicate') {
          join();
          join();
        }
        await Future<void>(() {});
        expect(returned, 0);
        expect(library.calls, 1);
      } finally {
        library.release.complete();
        await Future.wait(pending);
      }
      expect(library.calls, 1);
      expect(await outbox(), PlaybackReportEvent.stopped);
      if (mode == 'next tracker') {
        await start();
        expect(session.watchGeneration, greaterThan(generation));
        final before = library.calls;
        await session.finishActiveSession(flushRemote: true);
        expect(library.calls, before + 1);
        expect(await outbox(), PlaybackReportEvent.stopped);
      }
    });
  }

  test('a failed periodic save recovers on pause and closing in credits preserves the recommendation', () async {
    var calls = 0;
    final fixture = await _Fixture.create(
      sources: [(endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv')],
      beforeWrite: () async {
        if (++calls == 1) throw StateError('offline');
      },
      chapters: const [
        MediaChapter(index: 1, title: 'ED', kind: ChapterSegmentKind.ending, start: Duration(minutes: 23)),
      ],
    );
    addTearDown(fixture.close);
    final key = fixture.identity('a');
    fixture.identities[key.sourceKey] = key;
    await fixture.coordinator.openLogicalEpisode(fixture.episode, showToast: false);
    await fixture.watchTo30Seconds();
    expect(fixture.writes, isEmpty);
    await fixture.playTo(1390000, status: PlaybackStatus.paused);
    await fixture.coordinator.finishActiveSession();
    expect(calls, 3);
    expect(fixture.writes.map((r) => r.write.paused), [true, false]);
    expect(fixture.writes.map((r) => r.write.recommendNext), [false, true]);
    expect(fixture.writes.last.write.completed, isFalse);
    expect(fixture.writes.last.write.positionMs, 1390000);
  });

  test('queued final sample retains its own timestamp behind a pending report', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    var now = DateTime.utc(2026, 12, 17, 12);
    final fixture = await _Fixture.create(
      sources: [(endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv')],
      nowUtc: () => now,
      beforeWrite: () {
        if (!entered.isCompleted) entered.complete();
        return release.future;
      },
    );
    addTearDown(fixture.close);
    final key = fixture.identity('a');
    fixture.identities[key.sourceKey] = key;
    await fixture.coordinator.openLogicalEpisode(fixture.episode, showToast: false);
    await fixture.playTo(0, elapsedMs: 0);
    final playing = fixture.playTo(31000, elapsedMs: 31000);
    await entered.future;
    await fixture.playTo(35000, elapsedMs: 4000);
    final end = now = now.add(const Duration(seconds: 4));
    final closing = fixture.coordinator.finishActiveSession();
    now = now.add(const Duration(hours: 1));
    release.complete();
    await Future.wait([playing, closing]);
    expect(fixture.writes.map((r) => r.write.positionMs), [31000, 35000]);
    expect(fixture.writes.last.write.at, end);
    expect(fixture.writes.every((r) => r.identity == key), isTrue);
    final reopened = await fixture.coordinator.openLogicalEpisode(fixture.episode, showToast: false);
    expect(reopened.admission?.useOwnBreakpoint, isTrue);
    expect(fixture.opens.last.startPositionMs, 30000);
  });

  test(
    'first correct episode starts at zero, ignores chapter progress and isolated targets',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
        ],
      );
      addTearDown(fixture.close);
      fixture.identities[fixture.source('a').key] = fixture.identity('a');
      await fixture.commitGlobalProgress(600000, 300000);

      final result = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        showToast: false,
      );
      expect(result.succeeded, isTrue);
      expect(fixture.opens.single.startPositionMs, 0);
      expect(result.admission?.outcome, StreamAdmissionOutcome.zeroStart);
      expect(result.admission?.inheritProgress, isFalse);
      expect(result.admission?.inheritCompletion, isFalse);
      expect(result.admission?.inheritOffset, isFalse);

      await fixture.coordinator.finishActiveSession();
      fixture.identities[fixture.source('a').key] = fixture.identity(
        'a',
        revoked: true,
      );
      fixture.opens.clear();
      final blocked = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        showToast: false,
      );
      expect(blocked.succeeded, isFalse);
      expect(fixture.opens, isEmpty);
    },
  );

  test(
    'same revision retains tracker while changed revision resets and closes old partition',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
          (endpointId: 'disk', providerItemId: 'b', filename: 'b.mkv'),
        ],
      );
      addTearDown(fixture.close);
      final idA = fixture.identity('a', asset: 'asset-r1', binding: 'bind-r1');
      final idB = fixture.identity('b', asset: 'asset-r2', binding: 'bind-r1');
      fixture.identities[fixture.source('a').key] = idA;
      fixture.identities[fixture.source('b').key] = idB;

      final openedA = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(openedA.succeeded, isTrue);
      await fixture.watchTo30Seconds();
      expect(fixture.coordinator.activeWatchedMs, 30000);

      final same = await fixture.coordinator.switchActiveSource(
        fixture.source('a'),
        showToast: false,
      );
      expect(same.admission?.outcome, StreamAdmissionOutcome.exactInheritance);
      expect(same.admission?.reason, StreamAdmissionReason.sameAssetImmutableRevision);
      expect(same.admission?.inheritProgress, isTrue);
      expect(fixture.coordinator.activeWatchedMs, 30000);
      expect(fixture.opens.last.startPositionMs, 30000);

      final changed = await fixture.coordinator.switchActiveSource(
        fixture.source('b'),
        showToast: false,
      );
      expect(changed.succeeded, isTrue);
      expect(changed.admission?.inheritProgress, isFalse);
      expect(changed.admission?.inheritCompletion, isFalse);
      expect(changed.admission?.inheritOffset, isFalse);
      expect(fixture.coordinator.activeWatchedMs, 0);
      expect(fixture.opens.last.startPositionMs, 0);
      expect(
        fixture.writes.any(
          (record) =>
              record.identity == idA &&
              record.write.positionMs == 30000 &&
              record.write.episode == fixture.episode,
        ),
        isTrue,
        reason: 'closing the old version must write the old exact partition',
      );

      await fixture.coordinator.finishActiveSession();
      final reopened = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(reopened.succeeded, isTrue);
      expect(reopened.admission?.useOwnBreakpoint, isTrue);
      expect(reopened.admission?.inheritProgress, isFalse);
      expect(fixture.opens.last.startPositionMs, 30000);
    },
  );

  test(
    'mid-playback failure keeps same version confirmed pair timing and position',
    () async {
      final ep = LogicalEpisodeKey('series-a', 's1e1');
      final idA = StreamIdentity(
        episode: ep,
        sourceKey: (endpointId: 'disk', providerItemId: 'a'),
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-r1',
      );
      final idB = StreamIdentity(
        episode: ep,
        sourceKey: (endpointId: 'disk', providerItemId: 'b'),
        assetRevision: 'asset-r2',
        bindingRevision: 'bind-r1',
      );
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
          (endpointId: 'disk', providerItemId: 'b', filename: 'b.mkv'),
        ],
        identities: <SourceItemKey, StreamIdentity>{
          idA.sourceKey: idA,
          idB.sourceKey: idB,
        },
        policy: StreamAdmissionPolicy(
          confirmations: <StreamConfirmation>[StreamConfirmation(idA, idB)],
        ),
      );
      addTearDown(fixture.close);
      final opened = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(opened.succeeded, isTrue);
      await fixture.watchTo30Seconds();
      expect(fixture.coordinator.activeWatchedMs, 30000);

      final uriA = fixture.opens.last.request.uri;
      fixture.clock.nowMs += 1000;
      await fixture.coordinator.onPlaybackState(
        fixture.opens.last.generation,
        PlaybackState(
          status: PlaybackStatus.error,
          currentUri: uriA,
          position: const Duration(seconds: 30),
          duration: const Duration(minutes: 24),
        ),
      );
      for (var i = 0; i < 200 && fixture.opens.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await pumpEventQueue();
      }
      expect(fixture.opens, hasLength(2));
      expect(fixture.opens.last.source.key, idB.sourceKey);
      expect(fixture.opens.last.startPositionMs, 30000);
      expect(fixture.coordinator.activeWatchedMs, 30000);
      expect(
        fixture.coordinator.activeAdmission?.reason,
        StreamAdmissionReason.confirmedPair,
      );
      expect(fixture.coordinator.activeAdmission?.exactInheritance, isTrue);
      expect(fixture.coordinator.activeAdmission?.inheritOffset, isFalse);

      await fixture.playTo(30000, elapsedMs: 0);
      await fixture.playTo(40000, elapsedMs: 10000);
      expect(fixture.coordinator.activeWatchedMs, 40000);
    },
  );

  test(
    'unknown target never inherits and preserves the old version partition for continuation',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
          (endpointId: 'disk', providerItemId: 'b', filename: 'b.mkv'),
        ],
      );
      addTearDown(fixture.close);
      final idA = fixture.identity('a', asset: 'asset-r1', binding: 'bind-r1');
      fixture.identities[fixture.source('a').key] = idA;
      // Source b has no resolvable identity on purpose.

      await fixture.commitGlobalProgress(600000, 300000);
      final opened = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(opened.succeeded, isTrue);
      await fixture.watchTo30Seconds();

      final unknown = await fixture.coordinator.switchActiveSource(
        fixture.source('b'),
        showToast: false,
      );
      expect(unknown.succeeded, isTrue);
      expect(unknown.streamIdentity, isNull);
      expect(unknown.admission?.inheritProgress, isFalse);
      expect(unknown.admission?.inheritCompletion, isFalse);
      expect(unknown.admission?.inheritOffset, isFalse);
      expect(fixture.coordinator.activeWatchedMs, 0);
      expect(fixture.opens.last.startPositionMs, 0);
      expect(
        fixture.writes.every(
          (record) => record.identity.sourceKey != fixture.source('b').key,
        ),
        isTrue,
        reason: 'unknown targets must not write an exact partition',
      );
      expect(
        fixture.partitions[_identityKey(idA)]?.positionMs,
        30000,
      );

      final continued = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(continued.succeeded, isTrue);
      expect(continued.admission?.useOwnBreakpoint, isTrue);
      expect(continued.admission?.inheritProgress, isFalse);
      expect(fixture.opens.last.startPositionMs, 30000);
    },
  );

  test(
    'manual selection and first failure never inherit across versions; explicit nearby is not inheritance',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
          (endpointId: 'disk', providerItemId: 'b', filename: 'b.mkv'),
        ],
      );
      addTearDown(fixture.close);
      final idA = fixture.identity('a', asset: 'asset-r1', binding: 'bind-r1');
      final idB = fixture.identity('b', asset: 'asset-r2', binding: 'bind-r1');
      fixture.identities[fixture.source('a').key] = idA;
      fixture.identities[fixture.source('b').key] = idB;
      await fixture.commitGlobalProgress(600000, 300000);

      final first = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(first.succeeded, isTrue);
      await fixture.watchTo30Seconds();

      final nearby = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('b'),
        explicitNearbyAttempt: true,
        showToast: false,
      );
      expect(nearby.succeeded, isTrue);
      expect(nearby.admission?.outcome, StreamAdmissionOutcome.explicitNearby);
      expect(nearby.admission?.explicitNearbyAllowed, isTrue);
      expect(nearby.admission?.inheritProgress, isFalse);
      expect(nearby.admission?.inheritCompletion, isFalse);
      expect(nearby.admission?.inheritOffset, isFalse);
      expect(fixture.opens.last.startPositionMs, 0);
      expect(fixture.coordinator.activeWatchedMs, 0);

      await fixture.coordinator.finishActiveSession();
      fixture.opens.clear();
      fixture.writes.clear();
      fixture.failingUris.add(fixture.source('a').locator!);
      final failedOver = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(failedOver.succeeded, isTrue);
      expect(failedOver.activeSource?.key, fixture.source('b').key);
      expect(fixture.opens.single.source.key, fixture.source('b').key);
      expect(fixture.opens.single.startPositionMs, 0);
      expect(failedOver.admission?.inheritProgress, isFalse);
    },
  );

  test(
    'history restore and resume read exact partition; legacy bookmark needs same-source proof',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
        ],
      );
      addTearDown(fixture.close);
      final idA = fixture.identity('a', asset: 'asset-r1', binding: 'bind-r1');
      fixture.identities[fixture.source('a').key] = idA;
      await fixture.commitGlobalProgress(600000, 300000);
      fixture.partitions[_identityKey(idA)] = StreamPartitionProgress(
        positionMs: 120000,
        durationMs: 1440000,
        watchedMs: 120000,
        completed: false,
        lastWatchedAt: DateTime.utc(2026, 12, 17, 12),
      );

      final restored = await fixture.coordinator.openSeriesAction(
        fixture.seriesId,
        showToast: false,
      );
      expect(restored.succeeded, isTrue);
      expect(restored.action, isNotNull);
      expect(restored.admission?.useOwnBreakpoint, isTrue);
      expect(restored.admission?.inheritProgress, isFalse);
      expect(fixture.opens.last.startPositionMs, 120000);

      await fixture.coordinator.finishActiveSession();
      fixture.partitions.clear();
      fixture.opens.clear();
      final mismatch = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        legacyBookmark: (
          positionMs: 45000,
          at: DateTime.utc(2026, 12, 17, 12),
        ),
        legacySourceKey: (endpointId: 'disk', providerItemId: 'missing'),
        showToast: false,
      );
      expect(mismatch.succeeded, isTrue);
      expect(fixture.opens.last.startPositionMs, 0);

      await fixture.coordinator.finishActiveSession();
      fixture.opens.clear();
      final matched = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        legacyBookmark: (
          positionMs: 45000,
          at: DateTime.utc(2026, 12, 17, 12),
        ),
        legacySourceKey: fixture.source('a').key,
        showToast: false,
      );
      expect(matched.succeeded, isTrue);
      expect(fixture.opens.last.startPositionMs, 45000);
    },
  );

  test(
    'short or error EOF never completes; natural completion still completes',
    () async {
      final shortFixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
        ],
      );
      addTearDown(shortFixture.close);
      shortFixture.identities[shortFixture.source('a').key] =
          shortFixture.identity('a');
      await shortFixture.coordinator.openLogicalEpisode(
        shortFixture.episode,
        showToast: false,
      );
      await shortFixture.watchTo30Seconds();
      shortFixture.clock.nowMs += 1000;
      await shortFixture.coordinator.onPlaybackState(
        shortFixture.opens.last.generation,
        PlaybackState(
          status: PlaybackStatus.completed,
          currentUri: shortFixture.opens.last.request.uri,
          position: const Duration(seconds: 30),
          duration: const Duration(minutes: 24),
          errorMessage: 'short read: unexpected EOF',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await pumpEventQueue();
      expect(
        shortFixture.writes.every((record) => record.write.completed == false),
        isTrue,
      );
      expect((await shortFixture.episodeRow()).completed, isFalse);

      final naturalFixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
        ],
      );
      addTearDown(naturalFixture.close);
      naturalFixture.identities[naturalFixture.source('a').key] =
          naturalFixture.identity('a');
      await naturalFixture.coordinator.openLogicalEpisode(
        naturalFixture.episode,
        showToast: false,
      );
      await naturalFixture.watchTo30Seconds();
      naturalFixture.clock.nowMs += 1000;
      await naturalFixture.coordinator.onPlaybackState(
        naturalFixture.opens.last.generation,
        PlaybackState(
          status: PlaybackStatus.completed,
          currentUri: naturalFixture.opens.last.request.uri,
          position: const Duration(seconds: 30),
          duration: const Duration(minutes: 24),
        ),
      );
      await pumpEventQueue();
      expect(
        naturalFixture.writes.any((record) => record.write.completed),
        isTrue,
      );
      expect((await naturalFixture.episodeRow()).completed, isTrue);
    },
  );

  test('legacy without callbacks still resumes same-source legacy bookmark', () async {
    final fixture = await _Fixture.create(
      sources: const <_SourceSpec>[
        (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
      ],
      strict: false,
    );
    addTearDown(fixture.close);
    final result = await fixture.coordinator.openLogicalEpisode(
      fixture.episode,
      legacyBookmark: (
        positionMs: 936000,
        at: DateTime.utc(2026, 12, 17, 12),
      ),
      showToast: false,
    );
    expect(result.succeeded, isTrue);
    expect(fixture.opens.single.startPositionMs, 936000);
  });

  test(
    'community candidate opens directly without local library episode or virtual endpoint',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[],
        seriesId: 'community-series',
      );
      addTearDown(fixture.close);
      final episode = fixture.episode;
      final source = SourceItemRef(
        endpointId: 'community:demo',
        providerItemId: 'item-1',
        kind: MediaSourceKind.communityExtension,
        locator: 'vela-source://community:demo/item-1',
        seriesCanonicalId: episode.resolvedSeriesId,
        episodeKey: episode.episodeKey,
      );
      final identity = StreamIdentity(
        episode: episode,
        sourceKey: source.key,
        assetRevision: 'community-asset-r1',
        bindingRevision: 'community-bind-r1',
      );
      final request = MediaOpenRequest(
        uri: 'https://cdn.example.test/play/ep1.m3u8?token=temp-secret',
        headers: const <String, String>{'Referer': 'https://example.test/'},
        autoPlay: true,
      );
      final queueItem = MediaItem(
        id: source.providerItemId,
        providerId: source.endpointId,
        kind: MediaSourceKind.communityExtension,
        displayTitle: '社区剧集 第1集',
        locator: source.locator ?? 'vela-source://community:demo/item-1',
        duration: const Duration(minutes: 24),
      );
      final queue = <PlaybackQueueEntry>[
        PlaybackQueueEntry(
          item: queueItem,
          logicalEpisodeKey: episode,
          seriesDisplayTitle: '社区剧集',
          episodeDisplayTitle: '社区剧集 第1集',
          duration: const Duration(minutes: 24),
        ),
      ];

      final firstFrame = Completer<void>();
      final release = Completer<void>();
      fixture.beforeReturn = (generation, uri) async {
        await fixture.coordinator.onPlaybackState(generation, PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: uri,
          position: const Duration(seconds: 1),
          duration: const Duration(minutes: 24),
          tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
        ));
        firstFrame.complete();
        await release.future;
      };
      final pending = fixture.coordinator.openStreamCandidate(
        episode: episode,
        source: source,
        identity: identity,
        request: request,
        queue: queue,
        title: '社区剧集 第1集',
      );
      await firstFrame.future;
      fixture.coordinator.onVerifiedOutput(fixture.generation);
      release.complete();
      final result = await pending;
      expect(result.succeeded, isTrue);
      expect(result.logicalEpisode, episode);
      expect(result.activeSource?.key, source.key);
      expect(result.activeSource?.kind, MediaSourceKind.communityExtension);
      expect(result.admission?.outcome, StreamAdmissionOutcome.zeroStart);
      expect(result.streamIdentity, identity);
      expect(fixture.opens, hasLength(1));
      final opened = fixture.opens.single;
      expect(opened.startPositionMs, 0);
      expect(opened.request.uri, request.uri);
      expect(opened.request.headers, request.headers);
      expect(opened.queue.entries, hasLength(1));
      expect(opened.queue.currentIndex, 0);
      expect(
        opened.queue.entries.every(
          (entry) =>
              entry.item.locator != request.uri &&
              !entry.item.locator.contains('temp-secret'),
        ),
        isTrue,
      );
      final endpoints = await fixture.repo.readCatalogSnapshot(
        (view) => view.endpoints(),
      );
      expect(
        endpoints.where((endpoint) => endpoint.endpointId == source.endpointId),
        isEmpty,
      );
      final libraryRows = await fixture.repo.readCatalogSnapshot(
        (view) => view.episodes(episode.resolvedSeriesId),
      );
      expect(libraryRows, isEmpty);
      await fixture.playTo(2000, elapsedMs: 1000);
      expect(fixture.coordinator.activeWatchedMs, 1000);

      await fixture.watchTo30Seconds();
      expect(
        fixture.writes.any(
          (record) =>
              record.identity == identity && record.write.positionMs == 30000,
        ),
        isTrue,
      );
      await fixture.coordinator.finishActiveSession();
      expect(fixture.partitions[_identityKey(identity)]?.positionMs, 30000);
    },
  );

  test(
    'community revision change closes old partition and starts own or zero without bypass',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[],
        seriesId: 'community-series',
      );
      addTearDown(fixture.close);
      final episode = fixture.episode;
      SourceItemRef communitySource(String id) => SourceItemRef(
        endpointId: 'community:demo',
        providerItemId: id,
        kind: MediaSourceKind.communityExtension,
        locator: 'vela-source://community:demo/$id',
        seriesCanonicalId: episode.resolvedSeriesId,
        episodeKey: episode.episodeKey,
      );
      StreamIdentity communityIdentity(String id, String revision) =>
          StreamIdentity(
            episode: episode,
            sourceKey: communitySource(id).key,
            assetRevision: revision,
            bindingRevision: 'community-bind-r1',
          );
      MediaOpenRequest request(String id) => MediaOpenRequest(
        uri: 'https://cdn.example.test/play/$id.m3u8?token=temp-$id',
        startPosition: const Duration(seconds: 9),
      );
      List<PlaybackQueueEntry> queueFor(SourceItemRef source) =>
          <PlaybackQueueEntry>[
            PlaybackQueueEntry(
              item: MediaItem(
                id: source.providerItemId,
                providerId: source.endpointId,
                kind: MediaSourceKind.communityExtension,
                displayTitle: '社区剧集 第1集',
                locator:
                    source.locator ??
                    'vela-source://community:demo/${source.providerItemId}',
              ),
              logicalEpisodeKey: episode,
            ),
          ];

      final sourceA = communitySource('a');
      final idA = communityIdentity('a', 'rev-r1');
      final opened = await fixture.coordinator.openStreamCandidate(
        episode: episode,
        source: sourceA,
        identity: idA,
        request: request('a'),
        queue: queueFor(sourceA),
        title: '社区剧集 第1集',
      );
      expect(opened.succeeded, isTrue);
      expect(fixture.opens.last.startPositionMs, 0);
      await fixture.watchTo30Seconds();

      final sourceB = communitySource('b');
      final idB = communityIdentity('b', 'rev-r2');
      fixture.partitions[_identityKey(idA)] = const StreamPartitionProgress(
        positionMs: 30000,
        durationMs: 1440000,
        watchedMs: 30000,
      );
      final changed = await fixture.coordinator.openStreamCandidate(
        episode: episode,
        source: sourceB,
        identity: idB,
        request: request('b'),
        queue: queueFor(sourceB),
        title: '社区剧集 第1集',
        explicitNearbyAttempt: true,
      );
      expect(changed.succeeded, isTrue);
      expect(changed.admission?.inheritProgress, isFalse);
      expect(changed.admission?.inheritCompletion, isFalse);
      expect(changed.admission?.inheritOffset, isFalse);
      expect(changed.admission?.outcome, StreamAdmissionOutcome.explicitNearby);
      expect(fixture.opens.last.startPositionMs, 0);
      expect(fixture.coordinator.activeWatchedMs, 0);
      expect(
        fixture.writes.any(
          (record) =>
              record.identity == idA && record.write.positionMs == 30000,
        ),
        isTrue,
      );

      final sourceC = communitySource('c');
      final idC = communityIdentity('c', 'rev-r3');
      fixture.partitions[_identityKey(idC)] = const StreamPartitionProgress(
        positionMs: 12000,
        durationMs: 1440000,
        watchedMs: 12000,
        lastWatchedAt: null,
      );
      final own = await fixture.coordinator.openStreamCandidate(
        episode: episode,
        source: sourceC,
        identity: idC,
        request: request('c'),
        queue: queueFor(sourceC),
        title: '社区剧集 第1集',
      );
      expect(own.succeeded, isTrue);
      expect(own.admission?.useOwnBreakpoint, isTrue);
      expect(own.admission?.inheritProgress, isFalse);
      expect(fixture.opens.last.startPositionMs, 12000);
      await fixture.coordinator.finishActiveSession();
      final file = File(fixture.dataDir.child('recent_opens.json'));
      final payload = jsonDecode(await file.readAsString())['payload'] as Map;
      expect(payload.values.single['positionMs'], 12000);
    },
  );

  test(
    'strict startPositionMs never bypasses cross-version admission',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[
          (endpointId: 'disk', providerItemId: 'a', filename: 'a.mkv'),
          (endpointId: 'disk', providerItemId: 'b', filename: 'b.mkv'),
        ],
      );
      addTearDown(fixture.close);
      final idA = fixture.identity('a', asset: 'asset-r1', binding: 'bind-r1');
      final idB = fixture.identity('b', asset: 'asset-r2', binding: 'bind-r1');
      fixture.identities[fixture.source('a').key] = idA;
      fixture.identities[fixture.source('b').key] = idB;
      final opened = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('a'),
        showToast: false,
      );
      expect(opened.succeeded, isTrue);
      await fixture.watchTo30Seconds();

      final blocked = await fixture.coordinator.openLogicalEpisode(
        fixture.episode,
        preferredSource: fixture.source('b'),
        startPositionMs: 777000,
        showToast: false,
      );
      expect(blocked.succeeded, isTrue);
      expect(blocked.admission?.inheritProgress, isFalse);
      expect(fixture.opens.last.startPositionMs, 0);
      expect(fixture.coordinator.activeWatchedMs, 0);
    },
  );

  test(
    'explicit zero start overrides own breakpoint when inheritProgress is false',
    () async {
      final fixture = await _Fixture.create(
        sources: const <_SourceSpec>[],
        seriesId: 'community-series',
      );
      addTearDown(fixture.close);
      final episode = fixture.episode;
      final source = SourceItemRef(
        endpointId: 'community:demo',
        providerItemId: 'item-zero',
        kind: MediaSourceKind.communityExtension,
        locator: 'vela-source://community:demo/item-zero',
        seriesCanonicalId: episode.resolvedSeriesId,
        episodeKey: episode.episodeKey,
      );
      final identity = StreamIdentity(
        episode: episode,
        sourceKey: source.key,
        assetRevision: 'community-asset-r1',
        bindingRevision: 'community-bind-r1',
      );
      fixture.partitions[_identityKey(identity)] = const StreamPartitionProgress(
        positionMs: 23300,
        durationMs: 1440000,
        watchedMs: 23300,
        lastWatchedAt: null,
      );
      final request = MediaOpenRequest(
        uri: 'https://cdn.example.test/play/ep1.m3u8',
      );
      final queue = <PlaybackQueueEntry>[
        PlaybackQueueEntry(
          item: MediaItem(
            id: source.providerItemId,
            providerId: source.endpointId,
            kind: MediaSourceKind.communityExtension,
            displayTitle: '社区剧集 第1集',
            locator: source.locator!,
          ),
          logicalEpisodeKey: episode,
        ),
      ];
      final result = await fixture.coordinator.openStreamCandidate(
        episode: episode,
        source: source,
        identity: identity,
        request: request,
        queue: queue,
        title: '社区剧集 第1集',
        startPositionMs: 0,
      );
      expect(result.succeeded, isTrue);
      expect(result.admission?.useOwnBreakpoint, isTrue);
      expect(result.admission?.inheritProgress, isFalse);
      expect(fixture.opens.last.startPositionMs, 0);
    },
  );
}
