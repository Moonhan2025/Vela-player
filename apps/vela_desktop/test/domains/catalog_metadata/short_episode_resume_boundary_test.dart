import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

void main() {
  for (final (length, at, expected) in [
    (0, 18060, 18060),
    (18123, 6130, 6130),
    (18123, 17760, 17760),
    (18123, 17761, 0),
    (18123, 18060, 0),
    (18123, 18123, 0),
    (29000, 13999, 13999),
    (29000, 14000, 14000),
    (29000, 14001, 14001),
    (29000, 28419, 28419),
    (29000, 28420, 0),
    (30000, 14999, 14999),
    (30000, 15000, 15000),
    (30000, 15001, 15001),
    (30000, 29399, 29399),
    (30000, 29400, 0),
    (30000, 29937, 0),
    (30001, 15000, 15000),
    (30001, 15001, 0),
    (30001, 29938, 0),
    (31000, 15999, 15999),
    (31000, 16000, 0),
    (31000, 16001, 0),
    (1440000, 1424999, 1424999),
    (1440000, 1425000, 0),
    (1440000, 1439937, 0),
  ]) {
    test('opening $at of $length preserves bookmark and revision', () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final local = LocalFileMediaSourceProvider(historyStore: history);
      MediaItem item(String revision, String path) => MediaItem(
        id: 'e2', providerId: local.providerId, kind: MediaSourceKind.localFile,
        displayTitle: 'Episode 2', locator: path,
        metadata: {'localFileRevision': revision},
      );
      const path = 'fixture-e02.mkv';
      await history.upsert(RecentWatchEntry(
        locator: path, displayTitle: 'Episode 2', episodeKey: 'e2',
        localFileRevision: 'r1',
        lastPosition: Duration(milliseconds: at),
        duration: Duration(milliseconds: length),
        lastOpenedAt: DateTime.utc(2026),
      ));
      int start(MediaItem item) =>
          local.resolveLocalPlaybackStart(item).startPosition.inMilliseconds;
      expect(start(item('r2', path)), 0);
      expect(start(item('r1', 'other-e02.mkv')), 0);
      expect(start(item('r1', path)), expected);
      final old = history.findByLocator(path, fileRevision: 'r1')!;
      expect(old.lastPosition.inMilliseconds, at);
      expect(old.duration.inMilliseconds, length);
      expect(history.entries, hasLength(1));
    });
  }
}
