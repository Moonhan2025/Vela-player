import 'dart:async';
import 'dart:convert';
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

  Future<File> seed() async {
    await pipeline.loadLocalOnly(episodeKey: 'one');
    expect((await send('history')).persistedLocally, isTrue);
    expect((await send('history2')).persistedLocally, isTrue);
    return dir.listSync().whereType<File>().single;
  }

  Future<DanmakuLoadResult> readWith(File file, Future<String> Function() read) {
    final parent = Zone.current;
    return IOOverrides.runZoned(
      () => pipeline.loadLocalOnly(episodeKey: 'one'),
      createFile: (path) =>
          p.equals(file.path, path) ? _ReadFile(file, read) : parent.run(() => File(path)),
    );
  }

  test('one failed read blocks overwrite until reload merges all history', () async {
    final file = await seed();
    final before = await file.readAsBytes();
    var attempts = 0;
    await readWith(file, () async {
      if (++attempts == 1) {
        throw PathAccessException(file.path, const OSError());
      }
      return file.readAsString();
    });
    expect(attempts, 1);
    final result = await send('blocked');
    expect(await file.readAsBytes(), before);
    expect(result.persistedLocally, isFalse);
    expect(result.upstreamError, contains('未保存'));
    expect(
      pipeline.ownsPersonalKey(const DanmakuBindingKey(mediaCanonicalId: 'one', episodeKey: 'one')),
      isTrue,
    );
    await pipeline.loadLocalOnly(episodeKey: 'one');
    expect((await send('new')).persistedLocally, isTrue);
    expect((jsonDecode(await file.readAsString()) as List).map((e) => e['text']), [
      'history',
      'history2',
      'new',
    ]);
  });

  test('I/O failures and false misses leave both history and staging untouched', () async {
    final file = await seed();
    final before = await file.readAsBytes();
    final staging = await File('${file.path}.tmp').writeAsString('untouched');
    for (final error in [
      FileSystemException('read failure', file.path),
      PathNotFoundException(file.path, const OSError()),
    ]) {
      await readWith(file, () async => throw error);
      expect((await send('blocked')).persistedLocally, isFalse);
      expect(await file.readAsBytes(), before);
      expect(await staging.readAsString(), 'untouched');
    }
  });

  test('invalid and partially decodable files cannot be replaced', () async {
    final file = await seed();
    await file.writeAsBytes([0xff, 0xfe]);
    await pipeline.loadLocalOnly(episodeKey: 'one');
    expect((await send('blocked')).persistedLocally, isFalse);
    expect(await file.readAsBytes(), [0xff, 0xfe]);
    for (final raw in ['{', '{}', '', '[{"timestampMs":1,"text":"valid"},{}]']) {
      await file.writeAsString(raw);
      await pipeline.loadLocalOnly(episodeKey: 'one');
      expect((await send('blocked')).persistedLocally, isFalse);
      expect(await file.readAsString(), raw);
    }
    await file.writeAsString('[]');
    await pipeline.loadLocalOnly(episodeKey: 'one');
    expect((await send('saved')).persistedLocally, isTrue);
  });

  test('late success for old episode never unlocks failed current read', () async {
    final file = await seed();
    await pipeline.loadLocalOnly(episodeKey: 'two');
    expect((await send('two history', 'two')).persistedLocally, isTrue);
    final current = dir.listSync().whereType<File>().singleWhere((e) => e.path != file.path);
    await current.writeAsString('{');
    final started = Completer<void>();
    final release = Completer<void>();
    final lateLoad = readWith(file, () async {
      started.complete();
      await release.future;
      return file.readAsString();
    });
    await started.future;
    await pipeline.loadLocalOnly(episodeKey: 'two');
    release.complete();
    await lateLoad;
    expect((await send('blocked', 'two')).persistedLocally, isFalse);
    expect((await send('old')).persistedLocally, isFalse);
    expect(await current.readAsString(), '{');
    expect(pipeline.totalMergedCount, 0);
  });
}

class _ReadFile implements File {
  _ReadFile(this.file, this.read);
  final File file;
  final Future<String> Function() read;

  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) => read();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
