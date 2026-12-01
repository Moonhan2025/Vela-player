// S-06 regression: `DiskDanmakuBindingStore` must clean an orphaned
// `vela_danmaku_bindings.json.tmp` during the load phase so a crash between
// temp write and rename cannot leave a stale file behind.
//
// Self-contained so it never collides with the cold-start / wiring tests.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';

void main() {
  late Directory tempDir;
  late String bindingFile;
  late String tempFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_binding_tmp_sweep_');
    bindingFile = p.join(tempDir.path, 'vela_danmaku_bindings.json');
    tempFile = '$bindingFile.tmp';
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  DanmakuEpisodeBinding binding({
    required String episodeKey,
    required int episodeId,
  }) {
    return DanmakuEpisodeBinding(
      mediaCanonicalId: 'frieren',
      episodeKey: episodeKey,
      episodeId: episodeId,
      label: '葬送的芙莉莲 · $episodeKey',
      serverUrl: 'http://127.0.0.1:9321',
      serverLabel: 'danmu_api',
      updatedAt: DateTime.now(),
    );
  }

  Map<String, Object?> document() {
    return <String, Object?>{
      'version': DiskDanmakuBindingStore.schemaVersion,
      'bindings': <Object?>[
        binding(episodeKey: 'ep-disk', episodeId: 1001).toJson(),
      ],
    };
  }

  test('load deletes the orphaned .tmp and keeps the main file intact',
      () async {
    final payload = jsonEncode(document());
    await File(bindingFile).writeAsString(payload);
    // Simulates a process death between writeAsString and rename.
    await File(tempFile).writeAsString('{"version": 1, "bindings": [');
    expect(await File(tempFile).exists(), isTrue);

    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    await store.load();

    expect(await File(tempFile).exists(), isFalse,
        reason: 'the orphaned temp file must be swept during load');
    expect(await File(bindingFile).readAsString(), payload,
        reason: 'the main document must stay byte-identical');
    expect(store.isLoaded, isTrue);
    expect(store.length, 1);
    expect(
      store
          .get(
            const DanmakuBindingKey(
              mediaCanonicalId: 'frieren',
              episodeKey: 'ep-disk',
            ),
          )
          ?.episodeId,
      1001,
    );
  });

  test('a corrupt main document still loads and sheds the orphaned .tmp',
      () async {
    await File(bindingFile).writeAsString('{ not valid json');
    await File(tempFile).writeAsString('garbage');

    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    await store.load();

    expect(store.isLoaded, isTrue);
    expect(store.length, 0);
    expect(await File(tempFile).exists(), isFalse);
    // The corrupt main file is tolerated, not rewritten or deleted.
    expect(await File(bindingFile).exists(), isTrue);
  });

  test('a directory squatting on the .tmp path is left untouched', () async {
    await File(bindingFile).writeAsString(jsonEncode(document()));
    // `danmaku_binding_store_cold_start_test.dart` uses this squat to force
    // persistence failures; load must not delete it or fail.
    await Directory(tempFile).create(recursive: true);

    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    await store.load();

    expect(await Directory(tempFile).exists(), isTrue);
    expect(store.isLoaded, isTrue);
    expect(store.length, 1);
  });

  test('an absent .tmp is a no-op', () async {
    await File(bindingFile).writeAsString(jsonEncode(document()));
    final store = DiskDanmakuBindingStore(filePath: bindingFile);
    await store.load();
    expect(await File(bindingFile).exists(), isTrue);
    expect(store.length, 1);
  });
}