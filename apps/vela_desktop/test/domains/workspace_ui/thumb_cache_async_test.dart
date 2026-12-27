import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';

final _jpeg = base64Decode(
  '/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB'
  'AQEBAQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAA'
  'AAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=',
);

class _DirectoryProbe extends Fake implements Directory {
  _DirectoryProbe(this.directory);
  final Directory directory;
  int scans = 0;
  final started = Completer<void>();
  Completer<void>? pause;

  @override
  String get path => directory.path;

  @override
  Future<Directory> create({bool recursive = false}) =>
      directory.create(recursive: recursive);

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    scans++;
    if (!started.isCompleted) started.complete();
    await pause?.future;
    yield* directory.list(recursive: recursive, followLinks: followLinks);
  }
}

String _key(int i) => i.toRadixString(16).padLeft(16, '0');

Future<bool> _encode(String path) async {
  await File(path).writeAsBytes(_jpeg);
  return true;
}

void main() {
  late VelaDataDir data;
  late Directory thumbs;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('thumb_batch_');
    addTearDown(() => dir.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    thumbs = await Directory(data.child('thumbs')).create(recursive: true);
  });

  test('cover pipeline has no synchronous file metadata checks', () async {
    for (final path in [
      'media/recent_thumb_cache',
      'media/cover_tint_sampler',
      'media/local_library/hero_backdrop_builder',
      'media/local_library/library_cover_resolver',
      'ui/home_shelf_cover_coordinator',
    ]) {
      final source = await File('lib/src/$path.dart').readAsString();
      expect(
        source,
        isNot(matches(RegExp(r'\b(?:statSync|existsSync)\s*\('))),
        reason: path,
      );
    }
  });

  test('32 concurrent writes share one scan and preserve 256 posters', () async {
    File poster(int i) => File(p.join(thumbs.path, 'bgm_${_key(i)}.jpg'));
    for (var i = 0; i < 256; i++) {
      await poster(i).writeAsBytes(_jpeg);
    }
    final probe = _DirectoryProbe(thumbs);
    var syncStats = 0;
    final cache = IOOverrides.runZoned(
      () => RecentThumbCache(dataDir: data, maxEntries: 16),
      createDirectory: (_) => probe,
    );
    addTearDown(cache.close);
    await IOOverrides.runZoned(
      () async {
        final writes = await Future.wait(
          List.generate(32, (i) => cache.store(_key(i), _encode)),
        );
        expect(writes, everyElement(isNotNull));
        expect(probe.scans, 1);
        final files = await thumbs
            .list()
            .where((f) => !p.basename(f.path).startsWith('bgm_'))
            .toList();
        expect(files, hasLength(16));
        final hit = p.basenameWithoutExtension(files.first.path);
        final elapsed = Stopwatch()..start();
        for (var i = 0; i < 32; i++) {
          expect(await cache.lookupUsableCover(hit), isNotNull);
        }
        elapsed.stop();
        debugPrint(
          '32 hits: ${elapsed.elapsedMicroseconds} us, scans: ${probe.scans}, sync stat: $syncStats',
        );
        expect(probe.scans, 1);
        expect(syncStats, 0);
      },
      statSync: (path) {
        syncStats++;
        throw StateError('synchronous stat: $path');
      },
    );
    for (var i = 0; i < 256; i++) {
      expect(await poster(i).exists(), isTrue);
    }
  });

  test(
    'close during scan stops eviction and suppresses late completion',
    () async {
      final probe = _DirectoryProbe(thumbs)..pause = Completer<void>();
      final cache = IOOverrides.runZoned(
        () => RecentThumbCache(dataDir: data, maxEntries: 1),
        createDirectory: (_) => probe,
      );
      final oldest = File(p.join(thumbs.path, '${_key(0)}.jpg'));
      await oldest.writeAsBytes(_jpeg);
      await oldest.setLastModified(DateTime.utc(2001));
      final pending = cache.store(_key(1), _encode);
      await probe.started.future;
      cache.close();
      probe.pause!.complete();
      expect(await pending, isNull);
      expect(await oldest.exists(), isTrue);
      expect(await thumbs.list().length, 2);
    },
  );

  test(
    'a blocked poster cannot postpone an independent thumbnail eviction',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final client = MockClient((_) async {
        started.complete();
        await release.future;
        return http.Response.bytes(
          _jpeg,
          200,
          headers: {'content-type': 'image/jpeg'},
        );
      });
      addTearDown(client.close);
      final probe = _DirectoryProbe(thumbs);
      final cache = IOOverrides.runZoned(
        () =>
            RecentThumbCache(dataDir: data, maxEntries: 1, coverClient: client),
        createDirectory: (_) => probe,
      );
      addTearDown(cache.close);
      final poster = cache.ensureRemoteCover(
        _key(1),
        'https://images.example/poster.jpg',
      );
      await started.future;
      try {
        await Future.wait([
          cache.store(_key(1), _encode),
          cache.store(_key(2), _encode),
        ]);
        expect(probe.scans, 1);
        expect(
          await thumbs
              .list()
              .where((file) => file.path.endsWith('.jpg'))
              .length,
          1,
        );
      } finally {
        release.complete();
      }
      expect(await poster, isNotNull);
      expect(probe.scans, 2);
      expect(await thumbs.list().length, 2);
    },
  );

  test('hits refresh LRU and corrupt replacements are discarded', () async {
    final cache = RecentThumbCache(
      dataDir: data,
      maxTotalBytes: _jpeg.length * 2,
    );
    addTearDown(cache.close);
    for (var i = 0; i < 2; i++) {
      final file = await cache.store(_key(i), _encode);
      await file!.setLastModified(DateTime.utc(2001, 1, 1, i));
    }
    final refreshed = await cache.lookupUsableCover(_key(0));
    await cache.store(_key(2), _encode);
    expect(await cache.lookupUsableCover(_key(1)), isNull);
    expect(await cache.lookupUsableCover(_key(0)), isNotNull);
    await refreshed!.writeAsString('corrupt');
    expect(await cache.lookupUsableCover(_key(0)), isNull);
    expect(await refreshed.exists(), isFalse);
  });

  test(
    'closing during encode suppresses publication and cleans temp files',
    () async {
      final cache = RecentThumbCache(dataDir: data);
      final started = Completer<void>();
      final release = Completer<void>();
      final pending = cache.store(_key(1), (path) async {
        await _encode(path);
        started.complete();
        await release.future;
        return true;
      });
      await started.future;
      cache.close();
      release.complete();
      expect(await pending, isNull);
      expect(await cache.store(_key(2), _encode), isNull);
      expect(await thumbs.list().toList(), isEmpty);
    },
  );
}
