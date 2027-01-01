import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/local_queue_snapshot.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/local_revision_waiter.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

void main() {
  test('same files, different intent: discovery stops at the gap and explicit order survives', () async {
    final root = await Directory.systemTemp.createTemp('queue-order');
    final store = LocalWatchHistoryStore(persistToDisk: false);
    final local = LocalFileMediaSourceProvider(historyStore: store);
    final reader = LocalRevisionWaiter(local, store, null);
    addTearDown(() async {
      reader.dispose();
      await store.close();
      await root.delete(recursive: true);
    });
    final files = [
      for (final n in [11, 13])
        (File(
          p.join(root.path, 'Sample S01E$n.mkv'),
        )..writeAsBytesSync([n])).path.replaceAll('\\', '/'),
    ];
    final explicit = await reader.prepare(
      files,
      files.first,
      () => true,
      playlist: true,
    );
    expect(explicit.map((e) => e.item.locator), files);
    expect(automaticEpisodeIssue(explicit.first, explicit.last), isNull);
    for (final entries in [
      await reader.prepare(files, files.first, () => true, directory: true),
      await reader.prepare(
        const [],
        files.first,
        () => true,
        siblings: local,
        playlist: true,
      ),
    ]) {
      expect(entries.map((e) => e.episodeNumber), [11, 13]);
      expect(
        automaticEpisodeIssue(entries.first, entries.last),
        contains('12'),
      );
      final queue = PlaybackQueue(entries: entries, currentIndex: 0);
      expect(queue.jumpTo(1).current!.item.locator, files.last);
      expect(queue.current!.item.locator, files.first);
    }
    expect(
      await reader.prepare(files, files.first, () => false, directory: true),
      isEmpty,
    );
  });

  test('regular, absolute, restarted season, gap, duplicate and bonus stay distinct', () {
    PlaybackQueueEntry entry(int season, int number, {bool extra = false}) =>
        PlaybackQueueEntry(
          item: MediaItem(
            id: '$season-$number',
            providerId: 'source',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Episode $number',
            locator: 'item/$season/$number',
          ),
          seasonNumber: season,
          episodeNumber: number,
          isNonMainFeatureOverride: extra,
        );
    final first = entry(1, 11);
    for (final valid in [
      entry(1, 12),
      entry(2, 12),
      entry(2, 1),
      entry(1, 13, extra: true),
    ]) {
      expect(automaticEpisodeIssue(first, valid), isNull);
    }
    for (final gap in [
      first,
      entry(1, 13),
      entry(1, 10),
      entry(3, 1),
      entry(2, 14),
    ]) {
      expect(automaticEpisodeIssue(first, gap), isNotNull);
    }
  });
}
