import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/multi_source_playback_coordinator.dart';
import 'package:vela_desktop/src/app/stream_partition_binding.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

final DateTime _t0 = DateTime.utc(2026, 12, 17, 12);
final DateTime _t1 = _t0.add(const Duration(minutes: 1));
final DateTime _t2 = _t0.add(const Duration(minutes: 2));
final DateTime _t3 = _t0.add(const Duration(minutes: 3));
final DateTime _t4 = _t0.add(const Duration(minutes: 4));

SourceItemRef _source({
  String series = 'series:work',
  String episode = 's01e08',
  String endpointId = 'endpoint:a',
  String providerItemId = 'item:a',
  MediaSourceKind kind = MediaSourceKind.communityExtension,
  String? locator,
}) =>
    SourceItemRef(
      endpointId: endpointId,
      providerItemId: providerItemId,
      kind: kind,
      locator: locator ?? 'vela-source://community:demo/$providerItemId',
      seriesCanonicalId: series,
      episodeKey: episode,
    );

StreamIdentity _identity({
  LogicalEpisodeKey? episode,
  SourceItemRef? source,
  String? assetRevision = 'asset-r1',
  String? bindingRevision = 'bind-r1',
  String? part = 'part-main',
  bool trusted = false,
  String fingerprint = 'fp-1',
  bool conflicted = false,
  bool revoked = false,
}) {
  final ep = episode ?? LogicalEpisodeKey('series:work', 's01e08');
  final ref = source ??
      _source(
        series: ep.resolvedSeriesId,
        episode: ep.episodeKey,
        endpointId: 'endpoint:a',
        providerItemId: 'item:a',
      );
  return StreamIdentity(
    episode: ep,
    sourceKey: ref.key,
    assetRevision: assetRevision,
    bindingRevision: bindingRevision,
    part: part,
    timeline: trusted
        ? StreamTimelineEvidence(
            fingerprint: fingerprint,
            trackId: 'track-main',
            trusted: true,
          )
        : null,
    conflicted: conflicted,
    revoked: revoked,
  );
}

StreamPartitionWrite _write({
  required LogicalEpisodeKey episode,
  required SourceItemRef source,
  int positionMs = 30000,
  int durationMs = 1440000,
  int watchedMs = 30000,
  bool completed = false,
  bool eof = false,
  bool recommendNext = false,
  bool paused = false,
  DateTime? at,
}) =>
    StreamPartitionWrite(
      episode: episode,
      source: source,
      positionMs: positionMs,
      durationMs: durationMs,
      watchedMs: watchedMs,
      completed: completed,
      eof: eof,
      recommendNext: recommendNext,
      paused: paused,
      at: at ?? _t0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late VelaDataDir dataDir;
  SqliteLibraryRepository? current;
  late StreamPartitionBinding binding;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-stream-binding-');
    dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    current = await SqliteLibraryRepository.open(dataDir);
    binding = StreamPartitionBinding(
      repositoryResolver: () async => current,
    );
    addTearDown(() async {
      final repo = current;
      current = null;
      if (repo != null) await repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
  });

  test('resolveStreamIdentity never fabricates local, NAS or community revisions', () async {
    final episode = LogicalEpisodeKey('series:work', 's01e01');
    for (final kind in <MediaSourceKind>[
      MediaSourceKind.localFile,
      MediaSourceKind.privateCloud,
      MediaSourceKind.communityExtension,
    ]) {
      final source = _source(
        series: episode.resolvedSeriesId,
        episode: episode.episodeKey,
        kind: kind,
        locator: 'https://cdn.example.test/show/s01e01.mkv?token=temp-secret',
      );
      final facts = SourceItemFacts(
        sourceKey: source.key,
        availability: SourceItemAvailability.available,
        container: 'mkv',
        videoWidth: 1920,
        videoHeight: 1080,
        bitrateBps: 8000000,
        resolutionHint: '1080p',
        fileSizeBytes: 123456789,
        modifiedAt: DateTime.utc(2026, 12, 16, 8),
        etag: 'sha256-0123456789abcdef0123456789abcdef',
        directPlay: true,
        seasonNumber: 1,
        episodeNumber: 1,
      );
      expect(
        binding.resolveStreamIdentity(episode, source, facts),
        isNull,
        reason: 'weak facts/filename/URL must never become a revision: $kind',
      );
      expect(binding.resolveStreamIdentity(episode, source, null), isNull);
    }
  });

  test('callbacks pass directly to coordinator and persist community progress', () async {
    final StreamIdentityResolver resolve = binding.resolveStreamIdentity;
    final StreamPartitionReader read = binding.readStreamPartition;
    final StreamPartitionWriter write = binding.writeStreamPartition;
    final episode = LogicalEpisodeKey('community-series', 's01e01');
    final source = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'community:demo',
      providerItemId: 'item-a',
      locator: 'vela-source://community:demo/item-a',
    );
    final identity = _identity(
      episode: episode,
      source: source,
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
      part: null,
    );
    expect(resolve(episode, source, null), isNull);

    final library = WorkspaceLibraryCoordinator(
      catalogRepository: current,
      dataDir: dataDir,
      nowUtc: () => _t0,
    );
    final backend = MultiSourceTestBackend();
    var nowMs = 0;
    var generation = 0;
    final opens = <int>[];
    final coordinator = MultiSourcePlaybackCoordinator(
      workspaceLibrary: library,
      playerBackend: backend,
      openWithContext: (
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
        final next = ++generation;
        onGenerationAssigned(next);
        opens.add(startPositionMs);
        return true;
      },
      closeCurrentSession: () async {},
      pushToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      resolveStreamIdentity: resolve,
      readStreamPartition: read,
      writeStreamPartition: write,
      elapsedMs: () => nowMs,
      nowUtc: () => _t0,
    );
    addTearDown(() async {
      coordinator.dispose();
      await library.dispose();
      await backend.dispose();
    });

    const uri = 'https://cdn.example.test/play/a.m3u8?token=temp-secret';
    final queue = <PlaybackQueueEntry>[
      PlaybackQueueEntry(
        item: MediaItem(
          id: 'item-a',
          providerId: 'community:demo',
          kind: MediaSourceKind.communityExtension,
          displayTitle: '社区剧集 第1集',
          locator: 'vela-source://community:demo/item-a',
          duration: const Duration(minutes: 24),
        ),
        logicalEpisodeKey: episode,
      ),
    ];
    final opened = await coordinator.openStreamCandidate(
      episode: episode,
      source: source,
      identity: identity,
      request: const MediaOpenRequest(uri: uri, autoPlay: true),
      queue: queue,
      title: '社区剧集 第1集',
    );
    expect(opened.succeeded, isTrue);
    expect(opens, [0]);
    expect(opened.admission?.outcome, StreamAdmissionOutcome.zeroStart);
    expect(await read(identity), isNull);

    final activeGeneration = generation;
    coordinator.onVerifiedOutput(activeGeneration);
    await coordinator.onPlaybackState(
      activeGeneration,
      const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: uri,
        position: Duration.zero,
        duration: Duration(minutes: 24),
      ),
    );
    await pumpEventQueue();
    nowMs += 30000;
    await coordinator.onPlaybackState(
      activeGeneration,
      const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: uri,
        position: Duration(seconds: 30),
        duration: Duration(minutes: 24),
      ),
    );
    await pumpEventQueue();
    await coordinator.finishActiveSession();

    final stored = await read(identity);
    expect(stored, isNotNull);
    expect(stored!.positionMs, 30000);
    expect(stored.durationMs, 1440000);
    expect(stored.watchedMs, 30000);
    expect(stored.completed, isFalse);
    expect(stored.recommendNext, isFalse);
    expect(stored.lastWatchedAt, _t0);

    final continued = await binding.readContinueWatching(
      episode,
      originalSource: source.key,
    );
    expect(continued, isNotNull);
    expect(continued!.positionMs, 30000);
    expect(continued.sourceKey, source.key);

    await write(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 45000,
        watchedMs: 45000,
        at: _t1,
      ),
    );
    expect((await read(identity))!.positionMs, 45000);
  });

  test('write/read roundtrip persists across repository restart', () async {
    final episode = LogicalEpisodeKey('series:work', 's01e10');
    final source = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:a',
      providerItemId: 'item-a',
    );
    final identity = _identity(
      episode: episode,
      source: source,
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
      part: 'part-c',
    );
    expect(await binding.readStreamPartition(identity), isNull);
    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 12000,
        durationMs: 1440000,
        watchedMs: 12000,
        recommendNext: true,
        at: _t0,
      ),
    );
    final first = await binding.readStreamPartition(identity);
    expect(first, isNotNull);
    expect(first!.positionMs, 12000);
    expect(first.durationMs, 1440000);
    expect(first.watchedMs, 12000);
    expect(first.completed, isFalse);
    expect(first.recommendNext, isFalse);
    expect(first.lastWatchedAt, _t0);
    final rawFirst = await current!.readStreamProgress(identity);
    expect(rawFirst, isNotNull);
    expect(rawFirst!.revision, 1);
    expect(rawFirst.positionMs, 12000);
    expect(rawFirst.sourceKey, source.key);
    expect(rawFirst.assetRevision, 'asset-r1');
    expect(rawFirst.bindingRevision, 'bind-r1');

    await current!.close();
    current = null;
    current = await SqliteLibraryRepository.open(dataDir);
    final afterRestart = await binding.readStreamPartition(identity);
    expect(afterRestart, isNotNull);
    expect(afterRestart!.positionMs, 12000);
    expect(afterRestart.lastWatchedAt, _t0);

    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 15000,
        durationMs: 1440000,
        watchedMs: 15000,
        completed: false,
        eof: true,
        at: _t1,
      ),
    );
    final second = await binding.readStreamPartition(identity);
    expect(second, isNotNull);
    expect(second!.positionMs, 15000);
    expect(second.watchedMs, 15000);
    expect(second.completed, isTrue);
    expect(second.lastWatchedAt, _t1);
    final rawSecond = await current!.readStreamProgress(identity);
    expect(rawSecond!.revision, 2);

    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 0,
        watchedMs: 0,
        at: _t2,
      ),
    );
    expect((await current!.readStreamProgress(identity))!.revision, 2);
    final continued = await binding.readContinueWatching(
      episode,
      originalSource: source.key,
    );
    expect(continued, isNotNull);
    expect(continued!.positionMs, 15000);
    expect(continued.sourceKey, source.key);
  });

  test('isolates sources, revisions, trusted timeline and isolated identities', () async {
    final episode = LogicalEpisodeKey('series:work', 's01e11');
    final sourceA = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:a',
      providerItemId: 'item:a',
    );
    final sourceB = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:b',
      providerItemId: 'item:b',
    );
    final idA = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'bind-a',
      part: 'part-c',
    );
    final idB = _identity(
      episode: episode,
      source: sourceB,
      assetRevision: 'asset-b',
      bindingRevision: 'bind-b',
      part: 'part-c',
    );
    final idOtherAsset = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-r2',
      bindingRevision: 'bind-a',
      part: 'part-c',
    );
    final idOtherBinding = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'bind-b',
      part: 'part-c',
    );
    final idOtherPart = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'bind-a',
      part: 'part-other',
    );
    await binding.writeStreamPartition(
      idA,
      _write(episode: episode, source: sourceA, positionMs: 1000, watchedMs: 1000, at: _t0),
    );
    expect(await binding.readStreamPartition(idB), isNull);
    expect(await binding.readStreamPartition(idOtherAsset), isNull);
    expect(await binding.readStreamPartition(idOtherBinding), isNull);
    expect(await binding.readStreamPartition(idOtherPart), isNull);

    await binding.writeStreamPartition(
      idB,
      _write(episode: episode, source: sourceB, positionMs: 2000, watchedMs: 2000, at: _t1),
    );
    expect((await binding.readStreamPartition(idA))!.positionMs, 1000);
    expect((await binding.readStreamPartition(idB))!.positionMs, 2000);

    final trustedA = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'rev:01',
      part: 'part-c',
      trusted: true,
      fingerprint: 'fp-shared',
    );
    final trustedB = _identity(
      episode: episode,
      source: sourceB,
      assetRevision: 'asset-b',
      bindingRevision: 'rev:01',
      part: 'part-c',
      trusted: true,
      fingerprint: 'fp-shared',
    );
    final trustedOtherRevision = _identity(
      episode: episode,
      source: sourceB,
      assetRevision: 'asset-b',
      bindingRevision: 'rev:1',
      part: 'part-c',
      trusted: true,
      fingerprint: 'fp-shared',
    );
    final trustedOtherFingerprint = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'rev:01',
      part: 'part-c',
      trusted: true,
      fingerprint: 'fp-other',
    );
    await binding.writeStreamPartition(
      trustedA,
      _write(episode: episode, source: sourceA, positionMs: 3000, watchedMs: 3000, at: _t2),
    );
    expect((await binding.readStreamPartition(trustedB))!.positionMs, 3000);
    expect(await binding.readStreamPartition(trustedOtherRevision), isNull);
    expect(await binding.readStreamPartition(trustedOtherFingerprint), isNull);

    final conflicted = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'bind-a',
      part: 'part-c',
      conflicted: true,
    );
    final revoked = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'bind-a',
      part: 'part-c',
      revoked: true,
    );
    expect(await binding.readStreamPartition(conflicted), isNull);
    expect(await binding.readStreamPartition(revoked), isNull);
    await binding.writeStreamPartition(
      conflicted,
      _write(episode: episode, source: sourceA, positionMs: 9000, watchedMs: 9000, at: _t3),
    );
    await binding.writeStreamPartition(
      revoked,
      _write(episode: episode, source: sourceA, positionMs: 9000, watchedMs: 9000, at: _t3),
    );
    expect((await binding.readStreamPartition(idA))!.positionMs, 1000);

    await binding.writeStreamPartition(
      idA,
      _write(
        episode: LogicalEpisodeKey('series:work', 's01e12'),
        source: sourceA,
        positionMs: 8000,
        watchedMs: 8000,
        at: _t4,
      ),
    );
    expect((await binding.readStreamPartition(idA))!.positionMs, 1000);
  });

  test('late and concurrent writes never overwrite newer progress', () async {
    final episode = LogicalEpisodeKey('series:work', 's01e13');
    final source = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:a',
      providerItemId: 'item:a',
    );
    final identity = _identity(
      episode: episode,
      source: source,
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
      part: 'part-late',
    );
    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 30000,
        watchedMs: 30000,
        at: _t2,
      ),
    );
    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 10000,
        watchedMs: 10000,
        at: _t1,
      ),
    );
    final late = await binding.readStreamPartition(identity);
    expect(late!.positionMs, 30000);
    expect(late.watchedMs, 30000);
    expect((await current!.readStreamProgress(identity))!.revision, 1);

    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 33000,
        watchedMs: 33000,
        at: _t3,
      ),
    );
    await binding.writeStreamPartition(
      identity,
      _write(
        episode: episode,
        source: source,
        positionMs: 25000,
        watchedMs: 25000,
        at: _t2,
      ),
    );
    expect((await binding.readStreamPartition(identity))!.positionMs, 33000);

    final concurrentIdentity = _identity(
      episode: episode,
      source: source,
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
      part: 'part-concurrent',
    );
    await Future.wait(<Future<void>>[
      binding.writeStreamPartition(
        concurrentIdentity,
        _write(
          episode: episode,
          source: source,
          positionMs: 11000,
          watchedMs: 11000,
          at: _t1,
        ),
      ),
      binding.writeStreamPartition(
        concurrentIdentity,
        _write(
          episode: episode,
          source: source,
          positionMs: 22000,
          watchedMs: 22000,
          at: _t2,
        ),
      ),
    ]);
    final concurrent = await binding.readStreamPartition(concurrentIdentity);
    expect(concurrent, isNotNull);
    expect(concurrent!.positionMs, 22000);
    expect(concurrent.watchedMs, 22000);
    expect((await current!.readStreamProgress(concurrentIdentity))!.revision, greaterThanOrEqualTo(1));
  });

  test('continue watching keeps original source and protects partition', () async {
    final episode = LogicalEpisodeKey('series:work', 's01e14');
    final sourceA = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:a',
      providerItemId: 'item:a',
    );
    final sourceB = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:b',
      providerItemId: 'item:b',
    );
    final sourceC = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:c',
      providerItemId: 'item:c',
    );
    final idA = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'bind-a',
      part: 'part-c',
    );
    final idB = _identity(
      episode: episode,
      source: sourceB,
      assetRevision: 'asset-b',
      bindingRevision: 'bind-b',
      part: 'part-c',
    );
    await binding.writeStreamPartition(
      idA,
      _write(episode: episode, source: sourceA, positionMs: 5000, watchedMs: 5000, at: _t1),
    );
    await binding.writeStreamPartition(
      idB,
      _write(episode: episode, source: sourceB, positionMs: 9000, watchedMs: 9000, at: _t2),
    );
    final forA = await binding.readContinueWatching(
      episode,
      originalSource: sourceA.key,
    );
    expect(forA, isNotNull);
    expect(forA!.positionMs, 5000);
    expect(forA.sourceKey, sourceA.key);
    final forB = await binding.readContinueWatching(
      episode,
      originalSource: sourceB.key,
    );
    expect(forB, isNotNull);
    expect(forB!.positionMs, 9000);
    expect(forB.sourceKey, sourceB.key);
    expect(
      await binding.readContinueWatching(episode, originalSource: sourceC.key),
      isNull,
    );
    expect((await binding.readContinueWatching(episode))!.positionMs, 9000);

    final canonical = _identity(
      episode: episode,
      source: sourceA,
      assetRevision: 'asset-a',
      bindingRevision: 'rev:01',
      part: 'part-c',
      trusted: true,
      fingerprint: 'fp-original',
    );
    await binding.writeStreamPartition(
      canonical,
      _write(episode: episode, source: sourceA, positionMs: 7000, watchedMs: 7000, at: _t0),
    );
    final crossSource = await binding.readContinueWatching(
      episode,
      originalSource: sourceC.key,
    );
    expect(crossSource, isNotNull);
    expect(crossSource!.positionMs, 7000);
    expect(crossSource.sourceKey, isNull);
    expect(crossSource.timelineFingerprint, 'fp-original');

    final incompleteEpisode = LogicalEpisodeKey('series:work', 's01e15');
    final incompleteSource = _source(
      series: incompleteEpisode.resolvedSeriesId,
      episode: incompleteEpisode.episodeKey,
      endpointId: 'endpoint:a',
      providerItemId: 'item:a',
    );
    final incomplete = _identity(
      episode: incompleteEpisode,
      source: incompleteSource,
      assetRevision: null,
      bindingRevision: 'bind-1',
      part: 'part-c',
    );
    await binding.writeStreamPartition(
      incomplete,
      _write(
        episode: incompleteEpisode,
        source: incompleteSource,
        positionMs: 8000,
        watchedMs: 8000,
        at: _t4,
      ),
    );
    expect(await binding.readContinueWatching(incompleteEpisode), isNull);
    expect(
      await binding.readContinueWatching(
        incompleteEpisode,
        originalSource: incompleteSource.key,
      ),
      isNull,
    );
  });

  test('no trusted evidence keeps legacy same-source bookmark only', () async {
    const seriesId = 'series-legacy';
    const episodeKey = 's1e1';
    final episode = LogicalEpisodeKey(seriesId, episodeKey);
    final mediaDir = Directory(p.join(root.path, 'media'))..createSync(recursive: true);
    final mediaFile = File(p.join(mediaDir.path, 'a.mkv'))
      ..writeAsStringSync('fixture-legacy');
    final repo = current!;
    await repo.catalogTransaction((tx) async {
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: seriesId,
          displayTitle: 'Legacy Series',
          createdAt: _t0,
          updatedAt: _t0,
        ),
      );
      final endpoint = MediaSourceEndpoint(
        endpointId: 'disk',
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: 'disk',
        baseUri: Uri.directory(mediaDir.path),
      );
      await tx.putEndpoint(endpoint);
      final ref = SourceItemRef(
        endpointId: 'disk',
        providerItemId: 'a',
        kind: MediaSourceKind.localFile,
        locator: mediaFile.path,
        seriesCanonicalId: seriesId,
        episodeKey: episodeKey,
      );
      await tx.applyScanBatch(
        LibraryScanBatch(
          endpointId: 'disk',
          scanSessionId: 'scan-legacy-1',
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
      );
    });
    final library = WorkspaceLibraryCoordinator(
      catalogRepository: repo,
      dataDir: dataDir,
      nowUtc: () => _t0,
    );
    final backend = MultiSourceTestBackend();
    final starts = <int>[];
    final coordinator = MultiSourcePlaybackCoordinator(
      workspaceLibrary: library,
      playerBackend: backend,
      openWithContext: (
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
        onGenerationAssigned(1);
        starts.add(startPositionMs);
        return true;
      },
      closeCurrentSession: () async {},
      pushToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      resolveStreamIdentity: binding.resolveStreamIdentity,
      readStreamPartition: binding.readStreamPartition,
      writeStreamPartition: binding.writeStreamPartition,
      nowUtc: () => _t0,
    );
    addTearDown(() async {
      coordinator.dispose();
      await library.dispose();
      await backend.dispose();
    });

    final matched = await coordinator.openLogicalEpisode(
      episode,
      legacyBookmark: (positionMs: 45000, at: _t0),
      legacySourceKey: (endpointId: 'disk', providerItemId: 'a'),
      showToast: false,
    );
    expect(matched.succeeded, isTrue);
    expect(matched.streamIdentity, isNull);
    expect(coordinator.activePartitionIdentity, isNull);
    expect(starts.last, 45000);

    final mismatch = await coordinator.openLogicalEpisode(
      episode,
      legacyBookmark: (positionMs: 45000, at: _t0),
      legacySourceKey: (endpointId: 'disk', providerItemId: 'missing'),
      showToast: false,
    );
    expect(mismatch.succeeded, isTrue);
    expect(starts.last, 0);
  });

  test('handles missing, failing and closed repositories safely', () async {
    final episode = LogicalEpisodeKey('series:work', 's01e16');
    final source = _source(
      series: episode.resolvedSeriesId,
      episode: episode.episodeKey,
      endpointId: 'endpoint:a',
      providerItemId: 'item:a',
    );
    final identity = _identity(
      episode: episode,
      source: source,
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
      part: 'part-c',
    );

    final nullBinding = StreamPartitionBinding(
      repositoryResolver: () async => null,
    );
    expect(await nullBinding.readStreamPartition(identity), isNull);
    await nullBinding.writeStreamPartition(
      identity,
      _write(episode: episode, source: source, positionMs: 5000, watchedMs: 5000, at: _t0),
    );
    expect(await nullBinding.readContinueWatching(episode), isNull);

    var resolverCalls = 0;
    final failingBinding = StreamPartitionBinding(
      repositoryResolver: () async {
        resolverCalls++;
        throw StateError('resolver failed');
      },
    );
    expect(await failingBinding.readStreamPartition(identity), isNull);
    await failingBinding.writeStreamPartition(
      identity,
      _write(episode: episode, source: source, positionMs: 5000, watchedMs: 5000, at: _t0),
    );
    expect(await failingBinding.readContinueWatching(episode), isNull);
    expect(resolverCalls, greaterThanOrEqualTo(3));

    await binding.writeStreamPartition(
      identity,
      _write(episode: episode, source: source, positionMs: 5000, watchedMs: 5000, at: _t0),
    );
    final closedRepo = current!;
    await closedRepo.close();
    current = null;
    final closedBinding = StreamPartitionBinding(
      repositoryResolver: () async => closedRepo,
    );
    expect(await closedBinding.readStreamPartition(identity), isNull);
    await closedBinding.writeStreamPartition(
      identity,
      _write(episode: episode, source: source, positionMs: 6000, watchedMs: 6000, at: _t1),
    );
    expect(await closedBinding.readContinueWatching(episode), isNull);
  });
}
