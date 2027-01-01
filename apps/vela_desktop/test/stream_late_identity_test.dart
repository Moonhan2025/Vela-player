import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/display_info_coordinator.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/app/identity_evidence_sink.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/series_preference_coordinator.dart';
import 'package:vela_desktop/src/app/track_presentation_coordinator.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine;

const _fullLength = Duration(minutes: 24);
const _twelveMinutes = Duration(minutes: 12);
const _hashA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _hashB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

MediaEpisodeIdentity _identityFor({
  required String episodeKey,
  String canonicalId = 'show',
  String title = 'Show',
  String? seriesKey,
  int? episodeNumber,
  int? bangumiId,
  String? hash,
}) => MediaEpisodeIdentity(
  episodeKey: episodeKey,
  series: MediaIdentity(
    canonicalId: canonicalId,
    title: title,
    bangumiId: bangumiId,
    seriesKey: seriesKey,
  ),
  episodeIndex: episodeNumber ?? 1,
  episodeNumber: episodeNumber,
  partialFileHash16Mb: hash,
);

RecentWatchEntry _entry({
  required String locator,
  required String hash,
  String? displayTitle,
  String? seriesKey,
  int? episodeNumber,
  int? bangumiId,
  int slot = 0,
  Duration position = _twelveMinutes,
  Duration duration = _fullLength,
  DateTime? openedAt,
  String? strongVersionKey,
  String? localFileRevision,
}) => RecentWatchEntry(
  locator: locator,
  displayTitle: displayTitle ?? p.basename(locator),
  episodeKey: 'md5-$hash',
  lastPosition: position,
  duration: duration,
  lastOpenedAt: openedAt ?? DateTime.now().toUtc(),
  lastSlot: slot,
  partialHash16Mb: hash,
  bangumiSubjectId: bangumiId,
  seriesKey: seriesKey,
  episodeNumber: episodeNumber,
  strongVersionKey: strongVersionKey,
  localFileRevision: localFileRevision,
);

MediaItem _localItem(
  String locator, {
  MediaEpisodeIdentity? identity,
  Map<String, String> metadata = const <String, String>{},
}) =>
    MediaItem(
      id: 'late-item',
      providerId: 'fake',
      kind: MediaSourceKind.localFile,
      displayTitle: p.basename(locator),
      locator: locator,
      episodeIdentity: identity,
      metadata: metadata,
    );

MediaDisplayInfo _subjectInfo(int id, {String path = 'Anime S1 - 05.mkv'}) =>
    MediaDisplayInfo(
      identityKey: 'md5-$_hashB',
      primaryTitle: 'Anime S1',
      originalFileName: path,
      source: DisplayTitleSource.bangumiMatched,
      bangumiSubjectId: id,
      episodeNumber: 5,
    );

final class _QueueHarness {
  _QueueHarness({
    required this.history,
    required this.item,
    required this.identity,
    required this.playback,
  }) {
    display = DisplayInfoCoordinator(
      historyStore: history,
      readMedia: () => (item: item, identity: identity),
      readGeneration: () => generation,
    );
    danmaku = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: ControlCenterFakeMediaProvider(),
      readSession: () => (
        generation: generation,
        item: item,
        identity: identity,
        playback: playback,
        visible: true,
      ),
      readDisplayInfo: display.infoForItem,
      readInterpolatedPosition: () => playback.position,
      seekTo: (position) async {
        playback = playback.copyWith(position: position);
      },
      publishToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      onChanged: () {},
      persistToDisk: false,
    );
    queue = PlaybackQueueCoordinator(
      historyStore: history,
      mediaProvider: ControlCenterFakeMediaProvider(),
      readSession: () => (
        generation: generation,
        item: item,
        identity: identity,
        playback: playback,
        visible: true,
        open: isOpen,
      ),
      openMedia: (item, {showToast = true, recent, localQueue}) async {},
      isOpeningBlocked: () => false,
      hasCurrentMedia: (value) => isOpen && value == generation,
      attachDroppedFiles: (a, b, c, d) async {},
      autoResume: () => true,
      seekToInheritedPosition: (position) async {
        seeks.add(position);
        playback = playback.copyWith(position: position);
      },
      restoreInheritedSlot: (entry, value) async {
        restoredSlots.add(entry);
      },
      readPersistableSlot: () => slot,
      onChanged: () {},
    );
    queue.resetInheritance(hadDirectHistory: false);
  }

  final LocalWatchHistoryStore history;
  MediaItem item;
  MediaEpisodeIdentity? identity;
  PlaybackState playback;
  bool isOpen = true;
  int generation = 1;
  int slot = 0;
  final List<Duration> seeks = <Duration>[];
  final List<RecentWatchEntry> restoredSlots = <RecentWatchEntry>[];
  final ControlCenterFakeDanmakuPipeline pipeline =
      ControlCenterFakeDanmakuPipeline();
  late final DisplayInfoCoordinator display;
  late final DanmakuSessionCoordinator danmaku;
  late final PlaybackQueueCoordinator queue;

  IdentityEvidenceSink sink({bool inheritPlayback = true}) =>
      IdentityEvidenceSink(
        item: item,
        generation: generation,
        isCurrent: (value) => value == generation && isOpen,
        queue: queue,
        display: display,
        danmaku: danmaku,
        enqueue: (operation) async {
          await operation();
        },
        inheritPlayback: inheritPlayback,
      );
}

Future<void> _writeSplitFile(String path, int middleSeed) async {
  const headLength = 16 * 1024 * 1024;
  const blockLength = 64 * 1024;
  final headBlock = List<int>.generate(blockLength, (index) => index % 251);
  final middleBlock = List<int>.generate(
    blockLength,
    (index) => (index + middleSeed) % 251,
  );
  final sink = await File(path).open(mode: FileMode.write);
  try {
    var written = 0;
    while (written < headLength) {
      await sink.writeFrom(headBlock);
      written += headBlock.length;
    }
    await sink.writeFrom(headBlock);
    await sink.writeFrom(middleBlock);
    await sink.writeFrom(headBlock);
  } finally {
    await sink.close();
  }
}

Future<String> _videoFile(Directory root, String relative, int seed) async {
  final file = File(p.join(root.path, p.fromUri(relative)));
  await file.create(recursive: true);
  await file.writeAsBytes(
    List<int>.generate(96, (index) => (index + seed) % 251),
  );
  return file.path.replaceAll('\\', '/');
}

final class _Backend extends ControlCenterFakePlayerBackend {
  final StreamController<PlaybackState> _states =
      StreamController<PlaybackState>.broadcast(sync: true);
  final List<MediaOpenRequest> openRequests = <MediaOpenRequest>[];
  final List<Duration> seeks = <Duration>[];
  final Map<String, String> engineProperties = <String, String>{};
  PlaybackState _live = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _live;

  @override
  Stream<PlaybackState> get stateStream => _states.stream;

  void emit(PlaybackState state) {
    _live = state;
    if (!_states.isClosed) _states.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openRequests.add(request);
    emit(PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      position: request.startPosition,
      duration: _fullLength,
    ));
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seeks.add(position);
    emit(_live.copyWith(status: PlaybackStatus.playing, position: position));
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    engineProperties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async =>
      engineProperties[name] ?? await super.getEngineProperty(name);

  @override
  Future<void> dispose() async {
    await _states.close();
    await super.dispose();
  }
}

final class _OffsetPipeline extends ControlCenterFakeDanmakuPipeline {
  final StreamController<List<DanmakuSourceInfo>> _offsetSources =
      StreamController<List<DanmakuSourceInfo>>.broadcast();
  final List<(String, Duration)> offsetCalls = <(String, Duration)>[];
  List<DanmakuSourceInfo> _current = const <DanmakuSourceInfo>[];

  void emitSources(List<DanmakuSourceInfo> sources) {
    _current = sources;
    _offsetSources.add(sources);
  }

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => _offsetSources.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    emitSources(const <DanmakuSourceInfo>[
      DanmakuSourceInfo(
        sourceId: 'src-bili',
        providerName: 'bilibili',
        label: 'Bilibili',
        commentCount: 10,
      ),
    ]);
    return const DanmakuLoadResult(
      episodeKey: 'offset-ep',
      sources: <DanmakuSourceInfo>[
        DanmakuSourceInfo(
          sourceId: 'src-bili',
          providerName: 'bilibili',
          label: 'Bilibili',
          commentCount: 10,
        ),
      ],
      totalMergedCount: 10,
      densityBuckets: <DanmakuDensityBucket>[],
    );
  }

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {
    offsetCalls.add((sourceId, offset));
    _current = <DanmakuSourceInfo>[
      for (final source in _current)
        if (source.sourceId == sourceId)
          DanmakuSourceInfo(
            sourceId: source.sourceId,
            providerName: source.providerName,
            label: source.label,
            commentCount: source.commentCount,
            offset: offset,
            enabled: source.enabled,
          )
        else
          source,
    ];
    _offsetSources.add(_current);
  }

  @override
  Future<void> dispose() async {
    await _offsetSources.close();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('pure local normal flow resolves hash identity and zero start', () async {
    final tempDir = await Directory.systemTemp.createTemp('vela_late_pure_');
    addTearDown(() => tempDir.delete(recursive: true));
    final file = await _videoFile(tempDir, 'Show/Show - 01.mkv', 1);
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final hash = await LocalFileMediaSourceProvider.computePartial16MbMd5(file);
    final identity = await provider.resolveFromLocalFile(file);
    expect(identity?.partialFileHash16Mb, hash);
    final item = provider.createLocalPlaybackItem(file);
    expect(provider.resolveLocalPlaybackStart(item).startPosition, Duration.zero);

    final harness = _QueueHarness(
      history: history,
      item: item,
      identity: identity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 30),
        duration: _fullLength,
      ),
    );
    expect(
      harness.queue.claimInheritance(
        item,
        identity!,
        harness.generation,
        lateConfirmation: false,
      ),
      isNull,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);
    final saved = history.findByLocator(file)!;
    expect(saved.partialHash16Mb, hash);
    expect(saved.lastPosition, const Duration(seconds: 30));
  });

  test('old local same file keeps its direct breakpoint without late seek', () async {
    final tempDir = await Directory.systemTemp.createTemp('vela_late_local_');
    addTearDown(() => tempDir.delete(recursive: true));
    final file = await _videoFile(tempDir, 'Show/Show S1 - 05.mkv', 1);
    final hash = (await LocalFileMediaSourceProvider.computePartial16MbMd5(file))!;
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: file,
      hash: hash,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
      openedAt: DateTime.now().toUtc(),
    ));
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final item = provider.createLocalPlaybackItem(file);
    expect(provider.resolveLocalPlaybackStart(item).startPosition, _twelveMinutes);

    final harness = _QueueHarness(
      history: history,
      item: item,
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: _twelveMinutes,
        duration: _fullLength,
      ),
    )..slot = 1;
    harness.queue.resetInheritance(hadDirectHistory: true);
    await harness.queue.persistCurrentWatchProgress(force: true);
    expect(harness.seeks, isEmpty);
    expect(history.findByLocator(file)!.lastPosition, _twelveMinutes);
    expect(history.findByLocator(file)!.lastSlot, 1);
  });

  test('late identity after progressed playback cannot seek back or overwrite breakpoint', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Show S1 - 05.mkv',
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final harness = _QueueHarness(
      history: history,
      item: _localItem('new/Show S1 - 05.mkv'),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 60),
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(
      _identityFor(
        episodeKey: 'md5-$_hashA',
        canonicalId: 'show s1',
        title: 'Show S1',
        seriesKey: 'Show S1',
        episodeNumber: 5,
        bangumiId: 21,
        hash: _hashA,
      ),
      null,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'late identity must not seek after playback has progressed');
    expect(harness.playback.position, const Duration(seconds: 60));
    expect(
      history.findByLocator('new/Show S1 - 05.mkv')?.lastPosition,
      const Duration(seconds: 60),
    );
  });

  test('late Bangumi backfill after progress cannot seek, restore slot or overwrite breakpoint', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Anime S1 - 05.mkv',
      hash: _hashA,
      seriesKey: null,
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final harness = _QueueHarness(
      history: history,
      item: _localItem('new/Anime S1 - 05 BDRip.mkv'),
      identity: null,
      playback: PlaybackState(
        status: PlaybackStatus.playing,
        position: const Duration(seconds: 60),
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(
      _identityFor(
        episodeKey: 'md5-$_hashB',
        canonicalId: 'anime s1',
        title: 'Anime S1',
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        hash: _hashB,
      ),
      null,
    );
    expect(harness.seeks, isEmpty);
    harness.playback = harness.playback.copyWith(
      position: const Duration(seconds: 60),
    );
    sink.backfill(
      harness.generation,
      _subjectInfo(21, path: 'Anime S1 - 05 BDRip.mkv'),
      harness.item.locator,
    );
    await pumpEventQueue(times: 20);

    expect(harness.seeks, isEmpty,
        reason: 'late Bangumi confirmation must not rewind progressing playback');
    expect(harness.playback.position, const Duration(seconds: 60));
    expect(harness.restoredSlots, isEmpty);
    expect(
      history.findByLocator('new/Anime S1 - 05 BDRip.mkv')?.lastPosition,
      const Duration(seconds: 60),
    );
  });

  test('same chapter different content hash late identity cannot inherit old breakpoint', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Show S1 - 05.mkv',
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final harness = _QueueHarness(
      history: history,
      item: _localItem('new/Show S1 - 05 BDRip.mkv'),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 30),
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(
      _identityFor(
        episodeKey: 'md5-$_hashB',
        canonicalId: 'show s1',
        title: 'Show S1',
        seriesKey: 'Show S1',
        episodeNumber: 5,
        bangumiId: 21,
        hash: _hashB,
      ),
      null,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'a different content hash is a different version, not an inherited breakpoint');
    expect(harness.restoredSlots, isEmpty);
    expect(
      history.findByLocator('new/Show S1 - 05 BDRip.mkv')?.lastPosition,
      const Duration(seconds: 30),
    );
  });

  test('revoked manual binding late backfill cannot inherit old breakpoint', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Anime S1 - 05.mkv',
      hash: _hashA,
      seriesKey: null,
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final harness = _QueueHarness(
      history: history,
      item: _localItem('new/Anime S1 - 05 BDRip.mkv'),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    sink.correct(harness.generation, 99);
    sink.correct(harness.generation, null);
    await sink.resolve(
      _identityFor(
        episodeKey: 'md5-$_hashB',
        canonicalId: 'anime s1',
        title: 'Anime S1',
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        hash: _hashB,
      ),
      null,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);
    expect(harness.seeks, isEmpty);
    expect(harness.restoredSlots, isEmpty);
    expect(
      history.findByLocator('new/Anime S1 - 05 BDRip.mkv')?.lastPosition,
      Duration.zero,
    );

    sink.backfill(
      harness.generation,
      _subjectInfo(21, path: 'Anime S1 - 05 BDRip.mkv'),
      harness.item.locator,
    );
    await pumpEventQueue(times: 20);

    expect(harness.seeks, isEmpty,
        reason: 'a stale late backfill after revoking binding must not seek');
    expect(harness.restoredSlots, isEmpty);
    expect(
      history.findByLocator('new/Anime S1 - 05 BDRip.mkv')?.lastPosition,
      Duration.zero,
    );
  });

  test('same locator different episode cannot overwrite old breakpoint or metadata', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const locator = 'https://media.example.test/episode';
    await history.upsert(_entry(
      locator: locator,
      hash: _hashA,
      seriesKey: 'Old Show',
      episodeNumber: 1,
      bangumiId: 111,
      slot: 1,
    ));
    final item = MediaItem(
      id: 'new-episode',
      providerId: 'community:demo',
      kind: MediaSourceKind.communityExtension,
      displayTitle: 'New Show - 02',
      locator: locator,
    );
    final harness = _QueueHarness(
      history: history,
      item: item,
      identity: _identityFor(
        episodeKey: 'new-ep2',
        canonicalId: 'new show',
        title: 'New Show',
        seriesKey: 'New Show',
        episodeNumber: 2,
        hash: null,
      ),
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 60),
        duration: _fullLength,
      ),
    );
    harness.queue.resetInheritance(hadDirectHistory: true);
    await harness.queue.persistCurrentWatchProgress(force: true);

    var stored = history.findByLocator(locator)!;
    expect(stored.lastPosition, _twelveMinutes,
        reason: 'different episode sharing a locator must not overwrite the old breakpoint');
    expect(stored.lastSlot, 1);
    expect(stored.bangumiSubjectId, 111);
    expect(stored.episodeKey, 'md5-$_hashA');

    final sink = harness.sink();
    sink.backfill(
      harness.generation,
      _subjectInfo(222, path: 'New Show - 02.mkv'),
      locator,
    );
    await pumpEventQueue(times: 20);
    stored = history.findByLocator(locator)!;
    expect(stored.bangumiSubjectId, 111);
    expect(stored.seriesKey, 'Old Show');
    expect(stored.episodeNumber, 1);
  });

  test('network source unknown cut late identity cannot inherit old entry or slot', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Anime S1 - 05.mkv',
      hash: _hashA,
      seriesKey: 'Anime S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    const url = 'https://cdn.example.test/unknown-cut/ep5.m3u8';
    final harness = _QueueHarness(
      history: history,
      item: MediaItem(
        id: 'unknown-cut-ep5',
        providerId: 'community:demo',
        kind: MediaSourceKind.communityExtension,
        displayTitle: 'Anime S1 - 05',
        locator: url,
      ),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 30),
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(
      _identityFor(
        episodeKey: 'stream-ep5',
        canonicalId: 'anime s1',
        title: 'Anime S1',
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        bangumiId: 21,
        hash: null,
      ),
      null,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'unknown-cut network source must not inherit an old local breakpoint');
    expect(harness.restoredSlots, isEmpty);
    expect(history.findByLocator(url)?.lastPosition, const Duration(seconds: 30));
  });

  test('network source unknown cut at zero cannot inherit old entry or slot', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Anime S1 - 05.mkv',
      hash: _hashA,
      seriesKey: 'Anime S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    const url = 'https://cdn.example.test/unknown-cut/ep5-start.m3u8';
    final harness = _QueueHarness(
      history: history,
      item: MediaItem(
        id: 'unknown-cut-ep5-start',
        providerId: 'community:demo',
        kind: MediaSourceKind.communityExtension,
        displayTitle: 'Anime S1 - 05',
        locator: url,
      ),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(
      _identityFor(
        episodeKey: 'stream-ep5-start',
        canonicalId: 'anime s1',
        title: 'Anime S1',
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        bangumiId: 21,
        hash: null,
      ),
      null,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'an unverified network cut must not inherit a local breakpoint at start');
    expect(harness.restoredSlots, isEmpty);
    expect(history.findByLocator(url)?.lastPosition, Duration.zero);
  });

  test('same locator different episode does not resume old breakpoint in provider', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const locator = 'https://media.example.test/provider-episode';
    await history.upsert(_entry(
      locator: locator,
      hash: _hashA,
      seriesKey: 'Old Show',
      episodeNumber: 1,
      bangumiId: 111,
      slot: 1,
    ));
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final item = MediaItem(
      id: 'provider-new-episode',
      providerId: 'community:demo',
      kind: MediaSourceKind.communityExtension,
      displayTitle: 'New Show - 02',
      locator: locator,
      episodeIdentity: _identityFor(
        episodeKey: 'new-ep2',
        canonicalId: 'new show',
        title: 'New Show',
        seriesKey: 'New Show',
        episodeNumber: 2,
        hash: null,
      ),
    );
    expect(provider.resolveLocalPlaybackStart(item).startPosition, Duration.zero);
  });

  test('same locator stale metadata cannot overwrite another episode identity', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const locator = 'https://media.example.test/metadata-episode';
    await history.upsert(_entry(
      locator: locator,
      hash: _hashA,
      seriesKey: 'Old Show',
      episodeNumber: 1,
      bangumiId: 111,
      slot: 1,
    ));
    await history.updateRecentMetadata(
      locator,
      bangumiSubjectId: 222,
      seriesKey: 'New Show',
      episodeNumber: 2,
    );
    final stored = history.findByLocator(locator)!;
    expect(stored.bangumiSubjectId, 111);
    expect(stored.seriesKey, 'Old Show');
    expect(stored.episodeNumber, 1);
  });

  test('same episode WEB BD fresh open without same-version evidence cannot inherit', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const webLocator = 'WEB/Show S1 - 05.mkv';
    const bdLocator = 'BD/Show S1 - 05 BDRip.mkv';
    await history.upsert(_entry(
      locator: webLocator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final oldIdentity = _identityFor(
      episodeKey: 'md5-$_hashA',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashA,
    );
    final newIdentity = _identityFor(
      episodeKey: 'md5-$_hashB',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashB,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final oldItem = _localItem(webLocator, identity: oldIdentity);
    final newItem = _localItem(bdLocator, identity: newIdentity);
    expect(
      provider.resolveLocalPlaybackStart(newItem).startPosition,
      Duration.zero,
      reason: 'a different WEB/BD cut has no same-version resume evidence',
    );
    expect(
      provider.resolveLocalPlaybackStart(oldItem).startPosition,
      _twelveMinutes,
      reason: 'the original version must keep reliable direct resume',
    );

    final harness = _QueueHarness(
      history: history,
      item: newItem,
      identity: newIdentity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(newIdentity, null);
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'fresh WEB/BD open without a matching hash must not seek');
    expect(harness.restoredSlots, isEmpty);
    final original = history.findByLocator(webLocator)!;
    expect(original.lastPosition, _twelveMinutes);
    expect(original.lastSlot, 1);
    expect(original.partialHash16Mb, _hashA);
    final fresh = history.findByLocator(bdLocator)!;
    expect(fresh.lastPosition, Duration.zero);
    expect(fresh.duration, _fullLength);
    expect(fresh.partialHash16Mb, _hashB);
    expect(history.entries, hasLength(2));
  });

  test('same chapter different cut fresh open keeps own duration and timing', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const oldLocator = 'WEB/Show S1 - 05.mkv';
    const cutLocator = 'CUT/Show S1 - 05 Extended.mkv';
    const cutLength = Duration(minutes: 30);
    await history.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
      duration: _fullLength,
    ));
    final newIdentity = _identityFor(
      episodeKey: 'md5-$_hashB',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashB,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    expect(
      provider.resolveLocalPlaybackStart(
        _localItem(cutLocator, identity: newIdentity),
      ).startPosition,
      Duration.zero,
    );

    final harness = _QueueHarness(
      history: history,
      item: _localItem(cutLocator, identity: newIdentity),
      identity: newIdentity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: cutLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(newIdentity, null);
    expect(harness.seeks, isEmpty);
    expect(harness.restoredSlots, isEmpty);
    await harness.queue.persistCurrentWatchProgress(force: true);

    var cut = history.findByLocator(cutLocator)!;
    expect(cut.lastPosition, Duration.zero);
    expect(cut.duration, cutLength);
    expect(cut.partialHash16Mb, _hashB);
    final original = history.findByLocator(oldLocator)!;
    expect(original.lastPosition, _twelveMinutes);
    expect(original.duration, _fullLength);
    expect(original.lastSlot, 1);

    harness.playback = harness.playback.copyWith(
      position: const Duration(seconds: 40),
    );
    await harness.queue.persistCurrentWatchProgress(force: true);
    cut = history.findByLocator(cutLocator)!;
    expect(cut.lastPosition, const Duration(seconds: 40));
    expect(cut.duration, cutLength);
    expect(history.findByLocator(oldLocator)!.lastPosition, _twelveMinutes);
    expect(history.findByLocator(oldLocator)!.duration, _fullLength);
  });

  test('same path replaced file cannot inherit old breakpoint or overwrite original', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const locator = 'Show/Show S1 - 05.mkv';
    await history.upsert(_entry(
      locator: locator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final oldIdentity = _identityFor(
      episodeKey: 'md5-$_hashA',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashA,
    );
    final newIdentity = _identityFor(
      episodeKey: 'md5-$_hashB',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashB,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final newItem = _localItem(locator, identity: newIdentity);
    expect(provider.resolveLocalPlaybackStart(newItem).startPosition, Duration.zero);
    expect(
      history.findExactIdentityInheritance(newIdentity),
      isNull,
      reason: 'a replaced file hash is not a same-version inheritance source',
    );
    expect(
      provider.resolveLocalPlaybackStart(
        _localItem(locator, identity: oldIdentity),
      ).startPosition,
      _twelveMinutes,
    );

    final harness = _QueueHarness(
      history: history,
      item: newItem,
      identity: newIdentity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    )..queue.resetInheritance(hadDirectHistory: true);
    final sink = harness.sink();
    await sink.resolve(newIdentity, null);
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty);
    expect(harness.restoredSlots, isEmpty);
    final original = history.findByLocator(locator, partialHash16Mb: _hashA)!;
    expect(original.lastPosition, _twelveMinutes);
    expect(original.lastSlot, 1);
    expect(original.partialHash16Mb, _hashA);
    final replacement = history.findByLocator(locator, partialHash16Mb: _hashB)!;
    expect(replacement.lastPosition, Duration.zero);
    expect(replacement.partialHash16Mb, _hashB);
    expect(history.entries, hasLength(2));
  });

  test('late identity fresh open of another version cannot inherit or restore old slot', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const oldLocator = 'WEB/Show S1 - 05.mkv';
    const newLocator = 'BD/Show S1 - 05 BDRip.mkv';
    await history.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final newIdentity = _identityFor(
      episodeKey: 'md5-$_hashB',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashB,
    );
    final harness = _QueueHarness(
      history: history,
      item: _localItem(newLocator),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(newIdentity, null);
    harness.identity = newIdentity;
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'late hash identity without same-version evidence must not seek');
    expect(harness.restoredSlots, isEmpty);
    expect(history.findByLocator(oldLocator)!.lastPosition, _twelveMinutes);
    expect(history.findByLocator(oldLocator)!.lastSlot, 1);
    expect(history.findByLocator(newLocator)!.lastPosition, Duration.zero);
    expect(history.findByLocator(newLocator)!.partialHash16Mb, _hashB);
  });

  test('late identity reveals replaced same-path file without keeping old timing', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const locator = 'Show/Show S1 - 05.mkv';
    await history.upsert(_entry(
      locator: locator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    expect(
      provider.resolveLocalPlaybackStart(_localItem(locator)).startPosition,
      _twelveMinutes,
      reason: 'unknown-identity direct open still starts from the direct record',
    );
    final newIdentity = _identityFor(
      episodeKey: 'md5-$_hashB',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashB,
    );
    final harness = _QueueHarness(
      history: history,
      item: _localItem(locator),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: _twelveMinutes,
        duration: _fullLength,
      ),
    )..queue.resetInheritance(hadDirectHistory: true);
    final sink = harness.sink();
    await sink.resolve(newIdentity, null);
    harness.identity = newIdentity;
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, [Duration.zero],
        reason: 'late replacement evidence must reset old-version resume timing');
    expect(harness.playback.position, Duration.zero);
    expect(harness.restoredSlots, isEmpty);
    final original = history.findByLocator(locator, partialHash16Mb: _hashA)!;
    expect(original.lastPosition, _twelveMinutes);
    expect(original.lastSlot, 1);
    expect(original.partialHash16Mb, _hashA);
    final replacement = history.findByLocator(locator, partialHash16Mb: _hashB)!;
    expect(replacement.lastPosition, Duration.zero);
    expect(replacement.partialHash16Mb, _hashB);
    expect(history.entries, hasLength(2));
  });

  test('same content hash moved file inherits with strong version evidence', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const oldLocator = 'WEB/Show S1 - 05.mkv';
    const movedLocator = 'Moved/Show S1 - 05.mkv';
    await history.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
      strongVersionKey: 'same-version-strong-1',
    ));
    final identity = _identityFor(
      episodeKey: 'md5-$_hashA',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashA,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final item = _localItem(
      movedLocator,
      identity: identity,
      metadata: const <String, String>{
        'strongVersionKey': 'same-version-strong-1',
      },
    );
    expect(
      provider.resolveLocalPlaybackStart(item).startPosition,
      _twelveMinutes,
    );
    final harness = _QueueHarness(
      history: history,
      item: item,
      identity: identity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(identity, null);
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, [_twelveMinutes]);
    expect(harness.restoredSlots, hasLength(1));
    expect(harness.restoredSlots.single.locator, oldLocator);
    expect(history.findByLocator(movedLocator)!.lastPosition, _twelveMinutes);
  });

  test('user confirmation allows cross-cut inheritance while partial MD5 alone does not', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const oldLocator = 'WEB/Show S1 - 05.mkv';
    const newLocator = 'BD/Show S1 - 05 BDRip.mkv';
    await history.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
      localFileRevision: 'rev-old-1',
    ));
    final oldIdentityForScope = _identityFor(
      episodeKey: 'md5-$_hashA',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashA,
    );
    final newIdentity = _identityFor(
      episodeKey: 'md5-$_hashB',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashB,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final item = _localItem(
      newLocator,
      identity: newIdentity,
      metadata: const <String, String>{'localFileRevision': 'rev-new-1'},
    );
    expect(provider.resolveLocalPlaybackStart(item).startPosition, Duration.zero);
    await history.confirmSameVersion(
      firstLocator: oldLocator,
      firstFileRevision: 'rev-old-1',
      firstPartialHash16Mb: _hashA,
      firstChapterScope: history.chapterScopeFor(oldIdentityForScope),
      secondLocator: newLocator,
      secondFileRevision: 'rev-new-1',
      secondPartialHash16Mb: _hashB,
      secondChapterScope: history.chapterScopeFor(newIdentity),
    );
    expect(
      provider.resolveLocalPlaybackStart(item).startPosition,
      _twelveMinutes,
    );
    final harness = _QueueHarness(
      history: history,
      item: item,
      identity: newIdentity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(newIdentity, null);
    expect(harness.seeks, [_twelveMinutes]);
    expect(harness.restoredSlots, hasLength(1));
  });

  test('same content hash moved file without strong evidence cannot inherit', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    const oldLocator = 'WEB/Show S1 - 05.mkv';
    const movedLocator = 'Moved/Show S1 - 05.mkv';
    await history.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final identity = _identityFor(
      episodeKey: 'md5-$_hashA',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: _hashA,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    expect(
      provider.resolveLocalPlaybackStart(
        _localItem(movedLocator, identity: identity),
      ).startPosition,
      Duration.zero,
      reason: 'a partial MD5 match across locators is not strong version evidence',
    );
    expect(history.findExactIdentityInheritance(identity), isNull);
  });

  test('same head size duration different middle files cannot inherit by partial MD5', () async {
    final tempDir = await Directory.systemTemp.createTemp('vela_late_samehead_');
    addTearDown(() => tempDir.delete(recursive: true));
    final firstPath = p.join(tempDir.path, 'Show S1 - 05 WEB.mkv');
    final secondPath = p.join(tempDir.path, 'Show S1 - 05 BD.mkv');
    await _writeSplitFile(firstPath, 0);
    await _writeSplitFile(secondPath, 37);
    final firstFile = File(firstPath);
    final secondFile = File(secondPath);
    expect(firstFile.lengthSync(), secondFile.lengthSync());
    final firstHash = await LocalFileMediaSourceProvider.computePartial16MbMd5(firstPath);
    final secondHash = await LocalFileMediaSourceProvider.computePartial16MbMd5(secondPath);
    expect(firstHash, isNotNull);
    expect(secondHash, firstHash,
        reason: 'fixture must share the first 16 MiB and file size');

    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: firstPath,
      hash: firstHash!,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
      duration: _fullLength,
      strongVersionKey: 'same-head-strong-1',
    ));
    final identity = _identityFor(
      episodeKey: 'md5-$secondHash',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: secondHash,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final item = provider.createLocalPlaybackItem(secondPath, identity: identity);
    expect(
      provider.resolveLocalPlaybackStart(item).startPosition,
      Duration.zero,
      reason: 'same size, duration and head 16 MiB do not prove the middle is unchanged',
    );
    expect(history.findExactIdentityInheritance(identity), isNull);
    final confirmedItem = provider.createLocalPlaybackItem(
      secondPath,
      identity: identity,
      strongVersionKey: 'same-head-strong-1',
    );
    expect(
      provider.resolveLocalPlaybackStart(confirmedItem).startPosition,
      _twelveMinutes,
      reason: 'existing strong same-version evidence can still inherit',
    );
  });

  test('same path replaced file revision starts fresh and partitions original record', () async {
    final tempDir = await Directory.systemTemp.createTemp('vela_late_replace_');
    addTearDown(() => tempDir.delete(recursive: true));
    final path = p.join(tempDir.path, 'Show S1 - 05.mkv');
    await _writeSplitFile(path, 0);
    final firstHash = await LocalFileMediaSourceProvider.computePartial16MbMd5(path);
    expect(firstHash, isNotNull);
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final oldIdentity = _identityFor(
      episodeKey: 'md5-$firstHash',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: firstHash!,
    );
    final oldItem = provider.createLocalPlaybackItem(path, identity: oldIdentity);
    final oldHarness = _QueueHarness(
      history: history,
      item: oldItem,
      identity: oldIdentity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: _twelveMinutes,
        duration: _fullLength,
      ),
    )..slot = 1;
    oldHarness.queue.resetInheritance(hadDirectHistory: true);
    await oldHarness.queue.persistCurrentWatchProgress(force: true);
    final original = history.findByLocator(path);
    expect(original?.lastPosition, _twelveMinutes);
    expect(
      provider.resolveLocalPlaybackStart(oldItem).startPosition,
      _twelveMinutes,
      reason: 'an unchanged original file revision keeps reliable resume',
    );

    await _writeSplitFile(path, 53);
    await File(path).setLastModified(
      DateTime.now().add(const Duration(seconds: 2)),
    );
    final replacedHash = await LocalFileMediaSourceProvider.computePartial16MbMd5(path);
    expect(replacedHash, firstHash,
        reason: 'replacement preserves head 16 MiB and file size');
    final replacedItem = provider.createLocalPlaybackItem(path);
    expect(
      provider.resolveLocalPlaybackStart(replacedItem).startPosition,
      Duration.zero,
      reason: 'a replaced same-path file must not inherit the old revision breakpoint',
    );
    final oldRevision = oldItem.metadata['localFileRevision'];
    final newRevision = replacedItem.metadata['localFileRevision'];
    expect(oldRevision, isNotNull);
    expect(newRevision, isNotNull);
    expect(newRevision, isNot(oldRevision));
    final newIdentity = _identityFor(
      episodeKey: 'md5-$replacedHash',
      canonicalId: 'show s1',
      title: 'Show S1',
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      hash: replacedHash,
    );
    final newHarness = _QueueHarness(
      history: history,
      item: replacedItem,
      identity: newIdentity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration.zero,
        duration: _fullLength,
      ),
    )..queue.resetInheritance(hadDirectHistory: true);
    final newSink = newHarness.sink();
    await newSink.resolve(newIdentity, null);
    await newHarness.queue.persistCurrentWatchProgress(force: true);
    final preserved = history.findByLocator(path, fileRevision: oldRevision)!;
    expect(preserved.lastPosition, _twelveMinutes);
    expect(preserved.lastSlot, 1);
    final partition = history.findByLocator(path, fileRevision: newRevision)!;
    expect(partition.lastPosition, Duration.zero);
    expect(history.entries, hasLength(2));
    expect(
      provider.resolveLocalPlaybackStart(oldItem).startPosition,
      _twelveMinutes,
      reason: 'the original revision partition remains independently resumable',
    );
    expect(
      provider.resolveLocalPlaybackStart(replacedItem).startPosition,
      Duration.zero,
      reason: 'the replacement partition keeps its own fresh timing',
    );
  });

  test('late identity after natural completion cannot seek or clear completion', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    await history.upsert(_entry(
      locator: 'old/Show S1 - 05.mkv',
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
      slot: 1,
    ));
    final harness = _QueueHarness(
      history: history,
      item: _localItem('new/Show S1 - 05.mkv'),
      identity: null,
      playback: const PlaybackState(
        status: PlaybackStatus.completed,
        position: _fullLength,
        duration: _fullLength,
      ),
    );
    final sink = harness.sink();
    await sink.resolve(
      _identityFor(
        episodeKey: 'md5-$_hashA',
        canonicalId: 'show s1',
        title: 'Show S1',
        seriesKey: 'Show S1',
        episodeNumber: 5,
        bangumiId: 21,
        hash: _hashA,
      ),
      null,
    );
    await harness.queue.persistCurrentWatchProgress(force: true);

    expect(harness.seeks, isEmpty,
        reason: 'late identity after completion must not seek back into the episode');
    expect(harness.playback.status, PlaybackStatus.completed);
    expect(harness.playback.position, _fullLength);
    expect(
      history.findByLocator('new/Show S1 - 05.mkv')?.lastPosition,
      isNot(_twelveMinutes),
    );
  });

  test('late live series preference application preserves user subtitle offset', () async {
    final backend = _Backend();
    final settings = AppSettingsStore(persistToDisk: false);
    final preferences = ValueNotifier<PlaybackPreferences>(
      PlaybackPreferences.defaults,
    );
    addTearDown(preferences.dispose);
    final audio = AudioCoordinator(
      playerBackend: backend,
      persistToDisk: false,
    );
    addTearDown(audio.dispose);
    final tracks = TrackPresentationCoordinator(
      playerBackend: backend,
      readGeneration: () => 1,
      hasCurrentMedia: (_) => true,
      serialize: (operation) => operation(),
      preferences: preferences,
      pushToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      enableLocalFontProbe: false,
      settings: settings,
      audioCoordinator: audio,
      isDisposed: () => false,
      isInitialized: () => true,
      isCurrent: (_) => true,
      isOpen: () => true,
      readItem: () => null,
      readPlayback: () => const PlaybackState(status: PlaybackStatus.playing),
      readOpeningGeneration: () => 1,
      openingFailed: () => false,
      updatePreference: (update) async {
        preferences.value = update(preferences.value);
      },
      readEngineProperty: (_) async => '',
    );
    addTearDown(tracks.dispose);
    await tracks.resetEngineDelays(1);
    await tracks.setSubDelay(1.25);
    expect(backend.engineProperties['sub-delay'], '1.25');
    await tracks.applyLiveSeriesPreferences(null, 1);
    expect(
      backend.engineProperties['sub-delay'],
      '1.25',
      reason: 'late identity live refresh must not reset a user subtitle offset',
    );
  });

  test('late series refresh preserves user danmaku source offset', () async {
    final pipeline = _OffsetPipeline();
    addTearDown(pipeline.dispose);
    final danmaku = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: ControlCenterFakeMediaProvider(),
      readSession: () => (
        generation: 1,
        item: _localItem('offset/Offset - 01.mkv'),
        identity: null,
        playback: const PlaybackState(status: PlaybackStatus.playing),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      onChanged: () {},
      persistToDisk: false,
    );
    addTearDown(danmaku.dispose);
    danmaku.attach();
    pipeline.emitSources(const <DanmakuSourceInfo>[
      DanmakuSourceInfo(
        sourceId: 'src-bili',
        providerName: 'bilibili',
        label: 'Bilibili',
        commentCount: 10,
      ),
    ]);
    await pumpEventQueue(times: 8);
    await danmaku.adjustSourceOffset(
      'src-bili',
      const Duration(milliseconds: 500),
    );
    await pumpEventQueue(times: 4);
    expect(
      pipeline.offsetCalls.isNotEmpty &&
          pipeline.offsetCalls.last.$2 == const Duration(milliseconds: 500),
      isTrue,
    );
    await danmaku.applySeriesDanmakuPreferences(
      null,
      clearSourceAdjustments: true,
    );
    await pumpEventQueue(times: 8);
    expect(
      pipeline.offsetCalls.last.$2,
      const Duration(milliseconds: 500),
      reason: 'late identity series refresh must preserve the effective user danmaku offset',
    );
  });

  test('late first identity preserves session manual offsets while identity change and revoke clear them', () async {
    final backend = _Backend();
    final settings = AppSettingsStore(persistToDisk: false);
    final preferences = ValueNotifier<PlaybackPreferences>(
      PlaybackPreferences.defaults,
    );
    addTearDown(preferences.dispose);
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(audio.dispose);
    final tracks = TrackPresentationCoordinator(
      playerBackend: backend,
      readGeneration: () => 1,
      hasCurrentMedia: (_) => true,
      serialize: (operation) => operation(),
      preferences: preferences,
      pushToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      enableLocalFontProbe: false,
      settings: settings,
      audioCoordinator: audio,
      isDisposed: () => false,
      isInitialized: () => true,
      isCurrent: (_) => true,
      isOpen: () => true,
      readItem: () => null,
      readPlayback: () => const PlaybackState(status: PlaybackStatus.playing),
      readOpeningGeneration: () => 1,
      openingFailed: () => false,
      updatePreference: (update) async {
        preferences.value = update(preferences.value);
      },
      readEngineProperty: (_) async => '',
    );
    addTearDown(tracks.dispose);
    final pipeline = _OffsetPipeline();
    addTearDown(pipeline.dispose);
    final danmaku = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: ControlCenterFakeMediaProvider(),
      readSession: () => (
        generation: 1,
        item: _localItem('offset/Identity - 01.mkv'),
        identity: null,
        playback: const PlaybackState(status: PlaybackStatus.playing),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      onChanged: () {},
      persistToDisk: false,
    );
    addTearDown(danmaku.dispose);
    danmaku.attach();
    pipeline.emitSources(const <DanmakuSourceInfo>[
      DanmakuSourceInfo(
        sourceId: 'src-bili',
        providerName: 'bilibili',
        label: 'Bilibili',
        commentCount: 10,
      ),
    ]);
    await pumpEventQueue(times: 8);

    final enhancement = EnhancementCoordinator(
      qualityEngine: ControlCenterFakeQualityEngine(),
      playerBackend: backend,
      readMediaSession: () => (generation: 1, item: null, visible: false),
      applyHwdecPolicy: () async {},
      restoreHwdecPolicy: () async {},
      prepareManualSwitch: () async {},
      persistWatchProgress: () async {},
      enforceSpeedLock: ({bool announce = false}) {},
      setStatusMessage: (_) {},
      publishToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
        Duration duration = const Duration(milliseconds: 2800),
      }) {},
    );
    addTearDown(enhancement.dispose);
    final seriesPreference = SeriesPreferenceCoordinator(
      workspaceLibrary: WorkspaceLibraryCoordinator(),
      enhancementCoordinator: enhancement,
      danmakuCoordinator: danmaku,
      trackCoordinator: tracks,
      readGeneration: () => 1,
      isCurrent: (_) => true,
    );
    addTearDown(seriesPreference.dispose);

    await seriesPreference.prepareForSeries(
      seriesId: null,
      generation: 1,
      applyLive: true,
    );
    await tracks.setSubDelay(1.25);
    await danmaku.adjustSourceOffset(
      'src-bili',
      const Duration(milliseconds: 500),
    );
    await pumpEventQueue(times: 4);
    expect(backend.engineProperties['sub-delay'], '1.25');
    expect(
      pipeline.offsetCalls.last,
      ('src-bili', const Duration(milliseconds: 500)),
    );

    await seriesPreference.prepareForSeries(
      seriesId: 'series-late',
      generation: 1,
      preloadedPreference: const SeriesPreference(subtitleDelayMs: -350),
      applyLive: true,
    );
    await pumpEventQueue(times: 6);
    expect(
      backend.engineProperties['sub-delay'],
      '1.25',
      reason: 'late first identity must not overwrite session manual subtitle offset',
    );
    expect(
      pipeline.offsetCalls.last,
      ('src-bili', const Duration(milliseconds: 500)),
      reason: 'late first identity must not overwrite session manual danmaku offset',
    );

    await seriesPreference.prepareForSeries(
      seriesId: 'series-changed',
      generation: 1,
      preloadedPreference: const SeriesPreference(
        subtitleDelayMs: 800,
        danmakuOffsetMs: 1000,
      ),
      applyLive: true,
    );
    await pumpEventQueue(times: 6);
    expect(
      backend.engineProperties['sub-delay'],
      '0.8',
      reason: 'identity change must not carry the old manual subtitle offset',
    );
    expect(
      pipeline.offsetCalls.last,
      ('src-bili', const Duration(milliseconds: 1000)),
      reason: 'identity change must not carry the old manual danmaku adjustment',
    );

    await tracks.setSubDelay(1.5);
    await danmaku.adjustSourceOffset(
      'src-bili',
      const Duration(milliseconds: 200),
    );
    await pumpEventQueue(times: 4);
    expect(backend.engineProperties['sub-delay'], '1.5');
    expect(
      pipeline.offsetCalls.last,
      ('src-bili', const Duration(milliseconds: 1200)),
    );

    await seriesPreference.resetToGlobalDefaults(1, applyLive: true);
    await pumpEventQueue(times: 6);
    expect(
      backend.engineProperties['sub-delay'],
      '0',
      reason: 'revoking identity must not keep the old manual subtitle offset',
    );
    expect(
      pipeline.offsetCalls.last,
      ('src-bili', Duration.zero),
      reason: 'revoking identity must not keep the old manual danmaku offset',
    );
  });

  test('unverified version and subtitle track switch do not inherit manual offsets', () async {
    final backend = _Backend();
    final settings = AppSettingsStore(persistToDisk: false);
    final preferences = ValueNotifier<PlaybackPreferences>(
      PlaybackPreferences.defaults,
    );
    addTearDown(preferences.dispose);
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(audio.dispose);
    backend.emit(const PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: 'offset/Offset - 01.mkv',
      tracks: <TrackInfo>[
        TrackInfo(
          id: 's1',
          type: TrackType.subtitle,
          language: 'zh',
          title: 'Chinese',
          isSelected: true,
        ),
        TrackInfo(
          id: 's2',
          type: TrackType.subtitle,
          language: 'en',
          title: 'English',
          isSelected: false,
        ),
      ],
    ));
    final tracks = TrackPresentationCoordinator(
      playerBackend: backend,
      readGeneration: () => 1,
      hasCurrentMedia: (_) => true,
      serialize: (operation) => operation(),
      preferences: preferences,
      pushToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      enableLocalFontProbe: false,
      settings: settings,
      audioCoordinator: audio,
      isDisposed: () => false,
      isInitialized: () => true,
      isCurrent: (_) => true,
      isOpen: () => true,
      readItem: () => _localItem('offset/Offset - 01.mkv'),
      readPlayback: () => backend.currentState,
      readOpeningGeneration: () => 1,
      openingFailed: () => false,
      updatePreference: (update) async {
        preferences.value = update(preferences.value);
      },
      readEngineProperty: (_) async => '',
    );
    addTearDown(tracks.dispose);
    tracks.setSeriesPreferences(const SeriesPreference(subtitleDelayMs: -350));
    await tracks.resetEngineDelays(1);
    expect(backend.engineProperties['sub-delay'], '-0.35');
    await tracks.setSubDelay(1.25);
    expect(backend.engineProperties['sub-delay'], '1.25');

    await tracks.applyLiveSeriesPreferences(
      const SeriesPreference(subtitleDelayMs: 900),
      1,
      sameVerifiedTrack: false,
    );
    expect(
      backend.engineProperties['sub-delay'],
      '0.9',
      reason: 'unverified version must not inherit the old manual subtitle offset',
    );

    await tracks.setSubDelay(2.0);
    await tracks.selectTrack(TrackType.subtitle, 's2');
    expect(
      backend.engineProperties['sub-delay'],
      '0.9',
      reason: 'subtitle track switch must not carry the previous track offset',
    );

    final pipeline = _OffsetPipeline();
    addTearDown(pipeline.dispose);
    final danmaku = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: ControlCenterFakeMediaProvider(),
      readSession: () => (
        generation: 1,
        item: _localItem('offset/Offset - 01.mkv'),
        identity: null,
        playback: const PlaybackState(status: PlaybackStatus.playing),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      onChanged: () {},
      persistToDisk: false,
    );
    addTearDown(danmaku.dispose);
    danmaku.attach();
    pipeline.emitSources(const <DanmakuSourceInfo>[
      DanmakuSourceInfo(
        sourceId: 'src-bili',
        providerName: 'bilibili',
        label: 'Bilibili',
        commentCount: 10,
      ),
    ]);
    await pumpEventQueue(times: 8);
    await danmaku.adjustSourceOffset(
      'src-bili',
      const Duration(milliseconds: 500),
    );
    await danmaku.applySeriesDanmakuPreferences(
      const SeriesPreference(danmakuOffsetMs: 1000),
      sameVerifiedTrack: false,
    );
    await pumpEventQueue(times: 8);
    expect(
      pipeline.offsetCalls.last,
      ('src-bili', const Duration(milliseconds: 1000)),
      reason: 'unverified version must not inherit the old manual danmaku offset',
    );
  });

  test('danmaku identity change and revocation clear manual source offset', () async {
    var identity = _identityFor(
      episodeKey: 'ep-old',
      canonicalId: 'old-show',
      title: 'Old Show',
      seriesKey: 'Old Show',
      episodeNumber: 1,
      bangumiId: 11,
    );
    final pipeline = _OffsetPipeline();
    addTearDown(pipeline.dispose);
    final danmaku = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: ControlCenterFakeMediaProvider(),
      readSession: () => (
        generation: 1,
        item: _localItem('offset/Offset - 01.mkv'),
        identity: identity,
        playback: const PlaybackState(status: PlaybackStatus.playing),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (
        String title, {
        String? subtitle,
        VelaToastKind kind = VelaToastKind.info,
      }) {},
      onChanged: () {},
      persistToDisk: false,
    );
    addTearDown(danmaku.dispose);
    danmaku.attach();
    pipeline.emitSources(const <DanmakuSourceInfo>[
      DanmakuSourceInfo(
        sourceId: 'src-bili',
        providerName: 'bilibili',
        label: 'Bilibili',
        commentCount: 10,
      ),
    ]);
    await pumpEventQueue(times: 8);
    danmaku.refreshIdentity(identity, 1);
    await danmaku.adjustSourceOffset(
      'src-bili',
      const Duration(milliseconds: 500),
    );
    await pumpEventQueue(times: 4);
    expect(pipeline.offsetCalls.last.$2, const Duration(milliseconds: 500));

    final nextIdentity = _identityFor(
      episodeKey: 'ep-new',
      canonicalId: 'new-show',
      title: 'New Show',
      seriesKey: 'New Show',
      episodeNumber: 1,
      bangumiId: 12,
    );
    identity = nextIdentity;
    danmaku.refreshIdentity(nextIdentity, 1);
    await pumpEventQueue(times: 8);
    expect(
      pipeline.offsetCalls.last.$2,
      Duration.zero,
      reason: 'identity change must not carry the previous source offset',
    );

    await danmaku.adjustSourceOffset(
      'src-bili',
      const Duration(milliseconds: 300),
    );
    await pumpEventQueue(times: 4);
    expect(pipeline.offsetCalls.last.$2, const Duration(milliseconds: 300));
    final revokedIdentity = _identityFor(
      episodeKey: 'ep-new',
      canonicalId: 'new-show',
      title: 'New Show',
      seriesKey: 'New Show',
      episodeNumber: 1,
      bangumiId: null,
    );
    identity = revokedIdentity;
    danmaku.refreshIdentity(revokedIdentity, 1);
    await pumpEventQueue(times: 8);
    expect(
      pipeline.offsetCalls.last.$2,
      Duration.zero,
      reason: 'revoking identity must not carry the previous source offset',
    );
  });
}
