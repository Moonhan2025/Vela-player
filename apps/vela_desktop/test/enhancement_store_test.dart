import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';

// Delegate real bytes to a sibling File. Only fail the requested rename.
class _LockedTemp implements File {
  _LockedTemp(this.file, this.code, this.failures);
  final File file;
  final int code, failures;
  final blocked = Completer<void>();
  bool failOrdinary = false;
  int renames = 0, writes = 0;

  @override
  Future<File> writeAsString(String contents, {
    FileMode mode = FileMode.write, Encoding encoding = utf8, bool flush = false,
  }) async {
    writes++;
    await file.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
    return this;
  }

  @override
  File renameSync(String newPath) {
    if (++renames <= failures) {
      if (!blocked.isCompleted) blocked.complete();
      throw FileSystemException('busy', newPath, OSError('fixture', code));
    }
    return file.renameSync(newPath);
  }

  @override
  Future<File> rename(String newPath) async {
    if (failOrdinary) throw FileSystemException('subsequent failure', newPath);
    return file.rename(newPath);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_enhancement_store_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  String storePath() => p.join(tempDir.path, 'vela_enhancement.json');

  EnhancementPreferences prefs({
    bool enabled = true,
    EnhancementPreset preset = EnhancementPreset.s1UpscaleRife,
    String byorRoot = 'D:/byor/runtime',
  }) {
    return EnhancementPreferences(
      enabled: enabled,
      preset: preset,
      byorRoot: byorRoot,
    );
  }

  group('VelaEnhancementStore', () {
    test('missing file falls back to defaults without throwing', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();

      expect(store.isLoaded, isTrue);
      expect(store.preferences.enabled, isFalse);
      expect(store.preferences.preset, EnhancementPreset.s0Passthrough);
      expect(store.preferences.byorRoot, isEmpty);
      expect(File(storePath()).existsSync(), isFalse);
    });

    test('save then load round-trips every preference field', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();
      await store.save(prefs());
      await store.flush();

      final reloaded = VelaEnhancementStore(filePath: storePath());
      await reloaded.load();
      expect(reloaded.preferences.enabled, isTrue);
      expect(reloaded.preferences.preset, EnhancementPreset.s1UpscaleRife);
      expect(reloaded.preferences.byorRoot, 'D:/byor/runtime');

      final decoded = jsonDecode(File(storePath()).readAsStringSync());
      expect(decoded, isA<Map<String, dynamic>>());
      final map = decoded as Map<String, dynamic>;
      expect(map['schemaVersion'], EnhancementPreferences.schemaVersion);
      expect(map['preset'], 's1UpscaleRife');
    });

    test('atomic write leaves no .tmp sibling behind', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();
      await store.save(prefs(byorRoot: 'E:/byor'));
      await store.flush();

      expect(File(storePath()).existsSync(), isTrue);
      expect(File('${storePath()}.tmp').existsSync(), isFalse);
      // The main document is always valid JSON after a completed write.
      expect(
        () => jsonDecode(File(storePath()).readAsStringSync()),
        returnsNormally,
      );
    });

    test('serial queue keeps the last of many concurrent saves', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();

      final writes = <Future<void>>[
        for (var i = 0; i < 24; i++)
          store.save(prefs(byorRoot: 'D:/byor/$i')),
      ];
      await Future.wait(writes);
      await store.flush();

      final reloaded = VelaEnhancementStore(filePath: storePath());
      await reloaded.load();
      expect(reloaded.preferences.byorRoot, 'D:/byor/23');
      expect(File('${storePath()}.tmp').existsSync(), isFalse);
    });

    test('superseded edit never replaces disk when its successor fails', () async {
      final path = storePath();
      final seed = VelaEnhancementStore(filePath: path);
      await seed.save(prefs(byorRoot: 'original'));
      final original = await File(path).readAsBytes();
      final barrier = Completer<void>();
      final store = VelaEnhancementStore(filePath: path, writeBarrier: barrier.future);
      await store.load();
      final edit = store.saveWorkshop(prefs(byorRoot: 'obsolete'));
      final rejected = expectLater(edit, throwsStateError);
      final newer = prefs(byorRoot: 'session');
      final saved = IOOverrides.runZoned(
        () => store.save(newer),
        createFile: (_) => throw const FileSystemException('blocked'),
      );
      barrier.complete();
      await Future.wait([rejected, saved, store.flush()]);
      expect(store.preferences, same(newer));
      expect(await File(path).readAsBytes(), original);
      await store.saveWorkshop(newer);
      expect(await File(path).readAsBytes(), isNot(original));
    });

    test('workshop waits for disk and an older write cannot reclaim memory', () async {
      final barrier = Completer<void>();
      final store = VelaEnhancementStore(
        filePath: storePath(),
        writeBarrier: barrier.future,
      );
      await store.load();
      final before = store.preferences;
      final manual = store.saveWorkshop(prefs(byorRoot: 'first'));
      await Future<void>.delayed(Duration.zero);
      expect(store.preferences, same(before));
      final newer = prefs(byorRoot: 'later');
      final saved = store.save(newer);
      expect(store.preferences, same(newer));
      final rejected = expectLater(manual, throwsStateError);
      barrier.complete();
      await Future.wait([rejected, saved, store.flush()]);
      expect(store.preferences, same(newer));
      final reopened = VelaEnhancementStore(filePath: storePath());
      await reopened.load();
      expect(reopened.preferences.byorRoot, 'later');
    });

    test('failed writes keep their own result and leave the tail usable', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      final blocked = await Directory('${storePath()}.tmp').create();
      final local = prefs(byorRoot: 'session');
      final ordinary = store.save(local);
      final manual = store.saveWorkshop(prefs(byorRoot: 'manual'));
      await Future.wait([ordinary, expectLater(manual, throwsStateError)]);
      await store.flush();
      expect(store.preferences, same(local));
      expect(await File(storePath()).exists(), isFalse);
      await blocked.delete();
      final next = prefs(byorRoot: 'recovered');
      await store.saveWorkshop(next);
      expect(store.preferences, same(next));
      final reopened = VelaEnhancementStore(filePath: storePath());
      await reopened.load();
      expect(reopened.preferences.byorRoot, 'recovered');
    });

    test('workshop saves each queued snapshot and supports memory-only stores', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      final first = prefs(byorRoot: 'first');
      final last = prefs(byorRoot: 'last');
      final a = store.saveWorkshop(first);
      final b = store.saveWorkshop(last);
      await a;
      expect(store.preferences, same(first));
      final json = jsonDecode(File(storePath()).readAsStringSync());
      expect(EnhancementPreferences.fromJson(json)?.byorRoot, 'first');
      await b;
      expect(store.preferences, same(last));
      final memory = VelaEnhancementStore(filePath: storePath(), persistToDisk: false);
      await memory.saveWorkshop(first);
      expect(memory.preferences, same(first));
      final reopened = VelaEnhancementStore(filePath: storePath());
      await reopened.load();
      expect(reopened.preferences.byorRoot, 'last');
    });

    for (final (code, failures) in [(32, 1), (5, 2), (33, 1), (112, 1)]) {
      test('workshop atomic replacement with OS $code failing $failures times', () async {
        final store = VelaEnhancementStore(filePath: storePath());
        final original = prefs(byorRoot: 'original');
        final edit = prefs(byorRoot: 'edited');
        await store.saveWorkshop(original);
        final file = File('${storePath()}.tmp');
        final temp = _LockedTemp(file, code, failures);
        final retry = Platform.isWindows && code != 112;
        final success = retry && failures == 1;
        await IOOverrides.runZoned(() async {
          final saving = store.saveWorkshop(edit);
          if (success) {
            await saving;
          } else {
            await expectLater(saving, throwsA(isA<StateError>().having(
              (e) => e.message, 'redacted cause', contains('replace os=$code'),
            )));
          }
        }, createFile: (path) => path == file.path ? temp : Zone.root.run(() => File(path)));
        expect(temp.writes, 1);
        expect(temp.renames, retry ? 2 : 1);
        expect(store.preferences, same(success ? edit : original));
        final disk = VelaEnhancementStore(filePath: storePath());
        await disk.load();
        expect(disk.preferences.byorRoot, success ? 'edited' : 'original');
      });
    }

    test('a newer selection cancels a pending workshop replacement', () async {
      final store = VelaEnhancementStore(filePath: storePath());
      final file = File('${storePath()}.tmp');
      final temp = _LockedTemp(file, 32, 1);
      await store.saveWorkshop(prefs(byorRoot: 'original'));
      await IOOverrides.runZoned(() async {
        final rejected = expectLater(store.saveWorkshop(prefs(byorRoot: 'old')), throwsStateError);
        await temp.blocked.future;
        temp.failOrdinary = true;
        final current = store.save(prefs(byorRoot: 'current'));
        await Future.wait([rejected, current]);
      }, createFile: (path) => path == file.path ? temp : Zone.root.run(() => File(path)));
      expect(temp.renames, 1);
      expect(store.preferences.byorRoot, 'current');
      final disk = VelaEnhancementStore(filePath: storePath());
      await disk.load();
      expect(disk.preferences.byorRoot, 'original');
    });

    test('a live .tmp is never swept while a write is in flight', () async {
      final barrier = Completer<void>();
      final store = VelaEnhancementStore(
        filePath: storePath(),
        writeBarrier: barrier.future,
      );

      final write = store.save(prefs(byorRoot: 'F:/live'));
      // Let `_writeOnce` reach the barrier, then simulate the temp file it
      // owns while the write is queued.
      await Future<void>.delayed(Duration.zero);
      final liveTemp = File('${storePath()}.tmp')
        ..writeAsStringSync('live-write-in-progress');

      await store.load();
      expect(
        liveTemp.existsSync(),
        isTrue,
        reason: 'load sweep must not delete a temp file owned by a live write',
      );

      barrier.complete();
      await write;
      await store.flush();

      expect(File(storePath()).existsSync(), isTrue);
      expect(File('${storePath()}.tmp').existsSync(), isFalse);
    });

    test('orphaned .tmp from a killed process is swept on load', () async {
      final temp = File('${storePath()}.tmp')
        ..writeAsStringSync('{"schemaVersion":1,"enabled":tru');
      expect(temp.existsSync(), isTrue);

      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();

      expect(store.preferences.enabled, isFalse);
      expect(temp.existsSync(), isFalse);
    });

    test('corrupt JSON falls back to defaults and is not deleted', () async {
      final file = File(storePath())..writeAsStringSync('{not-json!!');
      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();

      expect(store.preferences, isNotNull);
      expect(store.preferences.enabled, isFalse);
      expect(store.preferences.preset, EnhancementPreset.s0Passthrough);
      expect(file.existsSync(), isTrue);
      expect(file.readAsStringSync(), '{not-json!!');
    });

    test('non-map JSON payload falls back to defaults', () async {
      File(storePath()).writeAsStringSync('[1,2,3]');
      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();
      expect(store.preferences.byorRoot, isEmpty);
    });

    test('vela_runtime.json sentinel bytes stay untouched', () async {
      final sentinel = File(p.join(tempDir.path, 'vela_runtime.json'))
        ..writeAsStringSync(
          '{"ajiRuntimeRoot":"X:/runtime-root","danmuApiEndpoint":"http://127.0.0.1:9321/87654321"}',
        );
      final before = sentinel.readAsBytesSync();

      final store = VelaEnhancementStore(filePath: storePath());
      await store.load();
      await store.save(prefs(byorRoot: 'G:/byor'));
      await store.flush();
      final reloaded = VelaEnhancementStore(filePath: storePath());
      await reloaded.load();
      await reloaded.save(prefs(enabled: false));

      expect(sentinel.readAsBytesSync(), before);
      expect(storePath(), isNot(contains('vela_runtime.json')));
    });

    test('save before load wins over the stale on-disk document', () async {
      final oldPrefs = EnhancementPreferences(
        enabled: false,
        preset: EnhancementPreset.s0Passthrough,
        byorRoot: 'D:/old-root',
      );
      File(storePath()).writeAsStringSync(jsonEncode(oldPrefs.toJson()));

      final barrier = Completer<void>();
      final store = VelaEnhancementStore(
        filePath: storePath(),
        writeBarrier: barrier.future,
      );
      final saveFuture = store.save(prefs(byorRoot: 'D:/new-root'));
      // The cold-start read observes the old document while the write is
      // still held; it must not clobber the newer in-memory snapshot.
      await store.load();
      expect(store.preferences.byorRoot, 'D:/new-root');

      barrier.complete();
      await saveFuture;
      await store.flush();

      final reloaded = VelaEnhancementStore(filePath: storePath());
      await reloaded.load();
      expect(reloaded.preferences.byorRoot, 'D:/new-root');
    });

    test('persistToDisk=false never touches the filesystem', () async {
      final store = VelaEnhancementStore(
        filePath: storePath(),
        persistToDisk: false,
      );
      await store.load();
      await store.save(prefs(byorRoot: 'C:/memory-only'));
      await store.flush();

      expect(store.preferences.byorRoot, 'C:/memory-only');
      expect(File(storePath()).existsSync(), isFalse);
      expect(File('${storePath()}.tmp').existsSync(), isFalse);
    });
  });
}
