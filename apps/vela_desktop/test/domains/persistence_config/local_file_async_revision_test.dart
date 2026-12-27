import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

class _AsyncOnly implements File {
  _AsyncOnly(this.file);
  final File file;
  int syncCalls = 0;
  int asyncCalls = 0;

  @override
  FileStat statSync() {
    syncCalls++;
    throw StateError('Unexpected synchronous stat');
  }

  @override
  Future<FileStat> stat() {
    asyncCalls++;
    return file.stat();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('async item and revision match sync with no synchronous stat', () async {
    final dir = await Directory.systemTemp.createTemp('vela_revision_');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/片名 01.mkv').writeAsBytes([1, 2, 3]);
    final store = LocalWatchHistoryStore(
      stateFilePath: '${dir.path}/history.json',
      persistToDisk: false,
    );
    final provider = LocalFileMediaSourceProvider(historyStore: store);
    final identity = MediaEpisodeIdentity(
      episodeKey: 'episode',
      series: MediaIdentity(canonicalId: 'series', title: '片名'),
      episodeIndex: 1,
      partialFileHash16Mb: 'a' * 32,
    );
    final path = file.path;
    final input = ' $path ';
    final revision = LocalFileMediaSourceProvider.localFileRevisionFor(path);
    expect(revision, startsWith('size:3:'));
    await store.upsert(
      RecentWatchEntry(
        locator: path,
        displayTitle: '片名',
        episodeKey: 'episode',
        lastPosition: const Duration(seconds: 1),
        duration: const Duration(minutes: 3),
        lastOpenedAt: DateTime.utc(2026),
        localFileRevision: revision,
        partialHash16Mb: identity.partialFileHash16Mb,
      ),
    );
    final sync = provider.createLocalPlaybackItem(
      input,
      identity: identity,
      strongVersionKey: ' strong1 ',
    );
    final probe = _AsyncOnly(file);
    await IOOverrides.runZoned(() async {
      expect(
        await LocalFileMediaSourceProvider.localFileRevisionForAsync(path),
        revision,
      );
      final item = await provider.createLocalPlaybackItemAsync(
        input,
        identity: identity,
        strongVersionKey: ' strong1 ',
      );
      expect(item.metadata, sync.metadata);
      expect(item.metadata['strongVersionKey'], 'strong1');
      expect(item.metadata['partialHash16Mb'], 'a' * 32);
      expect(item.duration, const Duration(minutes: 3));
      expect(
        (
          item.id,
          item.providerId,
          item.kind,
          item.locator,
          item.displayTitle,
          item.duration,
          item.episodeIdentity,
        ),
        (
          sync.id,
          sync.providerId,
          sync.kind,
          sync.locator,
          sync.displayTitle,
          sync.duration,
          sync.episodeIdentity,
        ),
      );
    }, createFile: (_) => probe);
    expect(probe.syncCalls, 0);
    expect(probe.asyncCalls, 2);
    await file.writeAsBytes([4, 5, 6, 7]);
    expect(
      (await provider.createLocalPlaybackItemAsync(path)).duration,
      isNull,
    );
    await file.delete();
    for (final missing in [path, dir.path]) {
      expect(
        await LocalFileMediaSourceProvider.localFileRevisionForAsync(missing),
        isNull,
      );
      expect(
        LocalFileMediaSourceProvider.localFileRevisionFor(missing),
        isNull,
      );
      expect(
        (await provider.createLocalPlaybackItemAsync(missing)).metadata,
        provider.createLocalPlaybackItem(missing).metadata,
      );
    }
  });
}
