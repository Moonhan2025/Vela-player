// M4 audit regression (Node 2, Minor 3b): the one-shot cold-start disk read
// must never clobber a binding written while that read was still in flight.
//
// Self-contained so it never collides with `danmaku_auto_load_wiring_test.dart`.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';

void main() {
  late Directory tempDir;
  late String bindingFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_binding_cold_start_');
    bindingFile = p.join(tempDir.path, 'vela_danmaku_bindings.json');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  DanmakuEpisodeBinding binding({
    required String episodeKey,
    required int episodeId,
    bool isManual = false,
  }) {
    return DanmakuEpisodeBinding(
      mediaCanonicalId: 'frieren',
      episodeKey: episodeKey,
      episodeId: episodeId,
      label: '葬送的芙莉莲 · $episodeKey',
      serverUrl: 'http://127.0.0.1:9321',
      serverLabel: 'danmu_api',
      updatedAt: DateTime.now(),
      isManual: isManual,
    );
  }

  for (final corrupt in [false, true]) {
    test('explicit reload clears a ${corrupt ? 'corrupt' : 'missing'} legacy snapshot', () async {
      final store = DiskDanmakuBindingStore(filePath: bindingFile);
      final old = binding(episodeKey: 'ep-old', episodeId: 1001);
      await store.put(old);
      await store.putSeries(DanmakuSeriesBinding(
        seriesKey: 'frieren',
        bangumiId: 400602,
        bangumiTitle: 'Frieren',
        serverUrl: old.serverUrl,
        serverLabel: old.serverLabel,
        updatedAt: old.updatedAt,
      ));
      await store.saveDanmakuPreferences({'opacity': 0.5});
      await store.setDanmakuSourceEnabled('danmu_api', false);
      await store.putDirectTarget(DanmakuDirectTargetBinding(
        mediaCanonicalId: old.mediaCanonicalId,
        episodeKey: old.episodeKey,
        platformId: 'bilibili',
        canonicalTargetKey: 'bilibili:video:BV1xx411c7mD:p2',
        updatedAt: old.updatedAt,
      ));
      expect(store.getDirectTarget(old.key), isNotNull);
      if (corrupt) {
        await File(bindingFile).writeAsString('{"bindings":[');
      } else {
        await File(bindingFile).delete();
      }
      await store.reload();
      expect(store.get(old.key), isNull);
      expect(store.seriesLength, 0);
      expect(store.danmakuPreferences, isNull);
      expect(store.danmakuSourceStates, isEmpty);
      expect(store.getDirectTarget(old.key), isNull);
      expect(await File('$bindingFile.corrupt.bak').exists(), corrupt);
    });
  }

  test('legacy reload precedes a queued write and close drains both', () async {
    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    final old = binding(episodeKey: 'ep-old', episodeId: 1001);
    final imported = binding(episodeKey: 'ep-imported', episodeId: 2002);
    final fresh = binding(episodeKey: 'ep-new', episodeId: 3003);
    await store.put(old);
    await File(bindingFile).writeAsString(jsonEncode({
      'version': DiskDanmakuBindingStore.schemaVersion,
      'bindings': [imported.toJson()],
    }));
    final reload = store.reload();
    final write = store.put(fresh);
    await store.close();
    await Future.wait([reload, write]);
    final reopened = DiskDanmakuBindingStore(filePath: bindingFile);
    await reopened.load();
    for (final snapshot in [store, reopened]) {
      expect(snapshot.get(old.key), isNull);
      expect(snapshot.get(imported.key)?.episodeId, 2002);
      expect(snapshot.get(fresh.key)?.episodeId, 3003);
    }
    await expectLater(store.put(old), throwsStateError);
  });

  test('a write landing during the cold-start read survives the import',
      () async {
    // Seed the document the way a previous session would have left it.
    await File(bindingFile).writeAsString(
      jsonEncode(<String, Object?>{
        'version': DiskDanmakuBindingStore.schemaVersion,
        'bindings': <Object?>[
          binding(episodeKey: 'ep-disk', episodeId: 1001).toJson(),
        ],
      }),
    );
    // Make persistence fail deterministically (a directory squatting on the
    // temp file path) so the seeded document cannot be rewritten between the
    // read and the import: only the memory ordering is under test.
    await Directory('$bindingFile.tmp').create(recursive: true);

    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    store.warmUp();
    // Lands before the disk read settles (its first await is file I/O while
    // this put only awaits an in-memory future).
    await store.put(binding(episodeKey: 'ep-fresh', episodeId: 2002));

    await store.load();

    expect(
      store.get(
        const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-disk',
        ),
      )?.episodeId,
      1001,
      reason: 'disk records must still be imported',
    );
    expect(
      store.get(
        const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-fresh',
        ),
      )?.episodeId,
      2002,
      reason: 'a cold-start write must never be wiped by the disk import',
    );
  });

  test('a corrupt document never wipes a write issued during the load',
      () async {
    // A truncated document is the realistic post-crash state.
    const corrupt = '{ "version": 1, "bindings": [';
    await File(bindingFile).writeAsString(corrupt);
    // Force persistence to fail deterministically (a directory squatting on
    // the temp path), so the corrupt document cannot be rewritten between the
    // read and the catch: only the memory ordering is under test.
    await Directory('$bindingFile.tmp').create(recursive: true);

    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    store.warmUp();
    // Lands while the disk read is in flight, i.e. after the pre-read
    // snapshot and before the catch restores it.
    await store.put(binding(episodeKey: 'ep-fresh', episodeId: 2002));

    await store.load();

    expect(store.isLoaded, isTrue);
    expect(store.length, 1, reason: 'the corrupt-read path must not clear');
    expect(
      store.get(
        const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-fresh',
        ),
      )?.episodeId,
      2002,
      reason: 'a corrupt document must never drop a concurrent cold-start write',
    );
    // The corrupt document itself is tolerated as-is, never rewritten.
    expect(await File(bindingFile).readAsString(), corrupt);
  });
}
