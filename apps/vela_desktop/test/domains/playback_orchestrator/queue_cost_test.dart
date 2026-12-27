import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/chapter_coordinator.dart';
import 'package:vela_desktop/src/app/danmaku_session/index.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/app/playback_event_coordinator.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/playback_stage_coordinator.dart';
import 'package:vela_desktop/src/app/system_watch_aids_coordinator.dart';
import 'package:vela_desktop/src/app/track_presentation_coordinator.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart'
    show ControlCenterFakePlayerBackend, kTestRuntimeConfig;

class _Backend extends ControlCenterFakePlayerBackend {
  final events = StreamController<PlaybackState>.broadcast(sync: true);
  @override
  Stream<PlaybackState> get stateStream => events.stream;
}

class _History extends LocalWatchHistoryStore {
  _History() : super(persistToDisk: false);
  int lookups = 0;

  @override
  RecentWatchEntry? findByLocator(
    String locator, {
    String? fileRevision,
    String? partialHash16Mb,
  }) {
    lookups++;
    return super.findByLocator(
      locator,
      fileRevision: fileRevision,
      partialHash16Mb: partialHash16Mb,
    );
  }
}

class _Queue extends PlaybackQueueCoordinator {
  _Queue(_History history) : super(
    historyStore: history,
    mediaProvider: LocalFileMediaSourceProvider(historyStore: history),
    readSession: () => throw StateError('unexpected session read'),
    openMedia: (item, {showToast = true, recent, localQueue}) async {},
    isOpeningBlocked: () => false,
    hasCurrentMedia: (_) => true,
    attachDroppedFiles: (_, _, _, _) async {},
    autoResume: () => false,
    seekToInheritedPosition: (_) async {},
    restoreInheritedSlot: (_, _) async {},
    readPersistableSlot: () => 0,
    onChanged: () {},
  );

  int snapshots = 0;
  int persistenceChecks = 0;
  @override
  PlaybackQueue localQueueSnapshot() {
    snapshots++;
    return super.localQueueSnapshot();
  }

  @override
  void maybePersistProgress() => persistenceChecks++;
}

class _Enhancement extends Fake implements EnhancementCoordinator {
  @override
  final ValueNotifier<int> activeSlotNotifier = ValueNotifier<int>(0);
  @override
  final downloadStateNotifier = ValueNotifier(EnhancementDownloadTaskState.idle);
  @override
  final ValueNotifier<bool> filterFailedNotifier = ValueNotifier(false);
  @override
  int get activeSlot => 0;
  @override
  QualitySlotSpec get activeSlotSpec => const QualitySlotSpec(
    slotIndex: 0,
    name: 'plain',
    tier: QualityTier.passthrough,
    backend: QualityBackendKind.passthrough,
  );
  @override
  void attach() {}
}

class _Policy extends Fake implements EnhancementPlaybackPolicy {
  @override
  bool get speedLocked => false;
  @override
  bool get needsDropSamples => false;
  @override
  void resetDropWindow() {}
}

class _Watch extends Fake implements SystemWatchAidsCoordinator {
  @override
  void onPlaybackActiveChanged(bool isPlaying) {}
}

class _Chapters extends Fake implements ChapterCoordinator {
  @override
  void onClockChanged(PlaybackState state) {}
}

class _Stage extends Fake implements PlaybackStageCoordinator {
  @override
  void pauseIfMinimized() {}
}

class _Tracks extends Fake implements TrackPresentationCoordinator {}

class _Danmaku extends Fake implements DanmakuSessionCoordinator {
  @override
  bool onPlaybackSample(PlaybackState state, {int? generation}) => false;
}

void main() {
  for (final online in [false, true]) {
    test('state samples do not reproject queue, online=$online', () async {
      final backend = _Backend();
      final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
      final history = _History();
      final queue = _Queue(history);
      final enhancement = _Enhancement();
      final danmaku = _Danmaku();
      const index = 37;
      final entries = List.generate(100, (i) {
        final stream = online && i == index;
        final item = MediaItem(
          id: 'id$i',
          providerId: 'fixture',
          kind: stream ? MediaSourceKind.communityExtension : MediaSourceKind.localFile,
          locator: 'item$i.mkv',
          displayTitle: 'video$i',
        );
        return PlaybackQueueEntry(
          item: item,
          localPath: stream ? null : item.locator,
          duration: const Duration(seconds: 9),
        );
      });
      final uri = entries[index].item.locator;
      final original = PlaybackQueue(entries: entries, currentIndex: index);
      queue.setQueue(original, uri, selected: true);
      final projected = queue.localQueueSnapshot();
      expect(projected.current?.item, same(original.current?.item));
      expect(history.lookups, online ? 99 : 100);
      queue.snapshots = 0;
      history.lookups = 0;
      final prefetched = <bool>[];
      int samples = 0;
      final coordinator = PlaybackEventCoordinator(
        playerBackend: backend,
        runtimeConfig: kTestRuntimeConfig,
        audioCoordinator: audio,
        systemWatchAidsCoordinator: _Watch(),
        enhancementCoordinator: enhancement,
        policy: _Policy(),
        readDanmaku: () => danmaku,
        playbackQueueCoordinator: queue,
        chapters: _Chapters(),
        tracks: _Tracks(),
        stage: _Stage(),
        droppedFiles: null,
        handleDroppedPaths: (_) async {},
        notifyListeners: () {},
        maybeRunSleepTimer: () {},
        readSession: () => (generation: 1, openingGeneration: 1, uri: uri, open: true),
        onOpeningSample: (_, _) => samples++,
        onStreamPrefetch: ({refresh = false}) => prefetched.add(refresh),
      );
      addTearDown(() async {
        coordinator.dispose();
        queue.dispose();
        enhancement.activeSlotNotifier.dispose();
        enhancement.filterFailedNotifier.dispose();
        enhancement.downloadStateNotifier.dispose();
        await audio.dispose();
        await backend.events.close();
        await backend.dispose();
      });
      coordinator.attach();
      for (final sec in [799, 800, 920]) {
        backend.events.add(PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: uri,
          duration: const Duration(seconds: 1000),
          position: Duration(seconds: sec),
        ));
      }
      expect(samples, 3);
      expect(queue.persistenceChecks, 3);
      expect(coordinator.playback.position.inSeconds, 920);
      expect(prefetched, online ? [false, true] : <bool>[]);
      expect(queue.queueListenable.value, same(original));
      expect((queue.snapshots, history.lookups), (0, 0));
    });
  }
}
