import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

void main() {
  late Directory dir;
  late VelaDanmakuPipeline pipeline;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('personal-');
    pipeline = VelaDanmakuPipeline(userDanmakuDir: dir.path);
  });
  tearDown(() async {
    await pipeline.dispose();
    await dir.delete(recursive: true);
  });

  Future<DanmakuSendResult> send(String text, [String episode = 'one']) => pipeline.sendComment(
    DanmakuSendRequest(episodeKey: episode, timestamp: const Duration(seconds: 1), text: text),
  );

  const offset = Duration(milliseconds: 750);
  void hidden(String id, Duration expectedOffset) {
    final info = pipeline.currentSources.singleWhere((s) => s.sourceId == id);
    expect(info.enabled, isFalse);
    expect(info.offset, expectedOffset);
    expect(pipeline.totalMergedCount, 0);
  }

  test('hidden personal history survives send, reload and restart', () async {
    const id = 'user_local';
    await pipeline.loadLocalOnly(episodeKey: 'one');
    expect((await send('first')).persistedLocally, isTrue);
    await pipeline.setSourceEnabled(id, false);
    await pipeline.setSourceOffset(id, offset);
    expect((await send('second')).persistedLocally, isTrue);
    hidden(id, offset);
    await pipeline.loadLocalOnly(episodeKey: 'one');
    hidden(id, offset);
    await pipeline.loadLocalOnly(episodeKey: 'two');
    expect((await send('another', 'two')).persistedLocally, isTrue);
    hidden(id, Duration.zero);
    await pipeline.dispose();
    pipeline = VelaDanmakuPipeline(userDanmakuDir: dir.path)
      ..applySourceStates(const [DanmakuSourceStateEntry(sourceKey: id, enabled: false)]);
    await pipeline.loadLocalOnly(episodeKey: 'one');
    hidden(id, Duration.zero);
    await pipeline.setSourceEnabled(id, true);
    expect(
      pipeline.queryWindow(const Duration(seconds: 2)).map((e) => e.text),
      unorderedEquals(['first', 'second']),
    );
  });

  for (final ext in ['xml', 'json']) {
    test('same $ext replacement and adjacent reload respect toggles and episode offsets', () async {
      final file = File(p.join(dir.path, 'adjacent.$ext'));
      Future<File> write(String text) => file.writeAsString(
        ext == 'xml'
            ? '<i><d p="1,1,25,16777215">$text</d></i>'
            : '[{"timestampMs":1000,"text":"$text"}]',
      );
      await write('old');
      Future<void> load(String episode) async {
        await pipeline.loadLocalOnly(episodeKey: episode, localSidecarPath: file.path);
      }

      await load('one');
      const id = 'local_sidecar';
      await pipeline.setSourceOffset(id, offset);
      await pipeline.setSourceEnabled(id, false);
      final imported = (await pipeline.attachLocalDanmakuFile(file.path))!.sourceId;
      await pipeline.setSourceOffset(imported, offset);
      await pipeline.setSourceEnabled(imported, false);
      await write('replacement');
      await pipeline.attachLocalDanmakuFile(file.path);
      hidden(imported, offset);
      await load('one');
      hidden(id, offset);
      await load('two');
      hidden(id, Duration.zero);
      await pipeline.setSourceEnabled(id, true);
      expect(pipeline.queryWindow(const Duration(seconds: 2)).single.text, 'replacement');
    });
  }
}
