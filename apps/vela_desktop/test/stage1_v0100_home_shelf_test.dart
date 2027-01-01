import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/home_shelf_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/platform/win32_wake_lock.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';

import 'control_center_ui_test.dart';

const _coverUrl = 'https://images.example/frieren.jpg';

// 1×1 baseline grayscale JPEG; the home cache must pass small files through.
final _jpeg = base64Decode(
  '/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB'
  'AQEBAQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAA'
  'AAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=',
);

RecentWatchEntry _episode(String title, int episode, {String? thumbnailKey}) =>
    RecentWatchEntry(
      locator: p.join('videos', '$title EP$episode.mkv'),
      displayTitle: '$title EP$episode.mkv',
      episodeKey: '$title-$episode',
      lastPosition: const Duration(minutes: 4),
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.utc(2026, 1, 1, 0, episode),
      thumbnailKey: thumbnailKey,
    );

Future<Uint8List> _renderPng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFF3366CC),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<({int width, int height})?> _decodeSize(Uint8List bytes) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(bytes);
    image = (await codec.getNextFrame()).image;
    return (width: image.width, height: image.height);
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandbox;
  late VelaDataDir dataDir;
  late Directory covers;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('vela_w3a_home_');
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': sandbox.path});
    covers = Directory(dataDir.child('thumbs'));
  });

  tearDown(() async {
    await sandbox.delete(recursive: true);
  });

  test('evicts the least recently used cover beyond the entry limit', () async {
    final cache = RecentThumbCache(dataDir: dataDir, maxEntries: 3);
    final keys = List.generate(4, (i) => deriveThumbnailCacheKey('entry $i'));
    for (var i = 0; i < keys.length; i++) {
      final file = await cache.store(keys[i], (path) async {
        await File(path).writeAsBytes(_jpeg, flush: true);
        return true;
      });
      expect(file, isNotNull);
      await file!.setLastModified(DateTime.utc(2026, 1, 1, 0, i));
    }
    expect(await File(p.join(covers.path, '${keys.first}.jpg')).exists(), isFalse);
    expect(await covers.list().length, 3);
  });

  test('evicts the oldest covers beyond the total byte budget', () async {
    final perFile = _jpeg.length;
    final cache = RecentThumbCache(
      dataDir: dataDir,
      maxTotalBytes: perFile * 2,
    );
    final keys = List.generate(3, (i) => deriveThumbnailCacheKey('bytes $i'));
    for (var i = 0; i < keys.length; i++) {
      await cache.store(keys[i], (path) async {
        await File(path).writeAsBytes(_jpeg, flush: true);
        return true;
      });
      await File(
        p.join(covers.path, '${keys[i]}.jpg'),
      ).setLastModified(DateTime.utc(2026, 1, 1, 0, i));
    }
    final remaining = (await covers.list().toList()).whereType<File>().toList();
    expect(remaining, hasLength(2));
    expect(
      remaining.map((file) => p.basename(file.path)),
      isNot(contains('${keys.first}.jpg')),
    );
  });

  test('refreshes access order when a cached cover is hit', () async {
    final cache = RecentThumbCache(dataDir: dataDir, maxEntries: 2);
    final keys = List.generate(3, (i) => deriveThumbnailCacheKey('hit $i'));
    for (var i = 0; i < 2; i++) {
      await cache.store(keys[i], (path) async {
        await File(path).writeAsBytes(_jpeg, flush: true);
        return true;
      });
      await File(
        p.join(covers.path, '${keys[i]}.jpg'),
      ).setLastModified(DateTime.utc(2026, 1, 1, 0, i));
    }

    var encoderCalls = 0;
    final hit = await cache.store(keys.first, (_) async {
      encoderCalls++;
      return false;
    });
    expect(hit?.path, p.join(covers.path, '${keys.first}.jpg'));
    expect(encoderCalls, 0);

    await cache.store(keys.last, (path) async {
      await File(path).writeAsBytes(_jpeg, flush: true);
      return true;
    });
    expect(await File(p.join(covers.path, '${keys.first}.jpg')).exists(), isTrue);
    expect(await File(p.join(covers.path, '${keys[1]}.jpg')).exists(), isFalse);
    expect(await File(p.join(covers.path, '${keys.last}.jpg')).exists(), isTrue);
  });

  test('purges empty or undecodable covers and fails open', () async {
    final cache = RecentThumbCache(dataDir: dataDir);
    await covers.create(recursive: true);

    final key = deriveThumbnailCacheKey('empty cover');
    final target = File(p.join(covers.path, '$key.jpg'));
    await target.writeAsBytes(const <int>[]);
    var writes = 0;
    final rebuilt = await cache.store(key, (path) async {
      writes++;
      await File(path).writeAsBytes(_jpeg, flush: true);
      return true;
    });
    expect(rebuilt?.path, target.path);
    expect(writes, 1);
    expect(await target.readAsBytes(), _jpeg);

    final corruptKey = deriveThumbnailCacheKey('corrupt cover');
    final corrupt = File(p.join(covers.path, '$corruptKey.jpg'));
    await corrupt.writeAsBytes(const <int>[0xFF, 0xD8, 0, 0xFF, 0xD9]);
    final remote = RecentThumbCache(
      dataDir: dataDir,
      coverClient: MockClient((_) async => http.Response.bytes(_jpeg, 200, headers: {'content-type': 'image/jpeg'})),
    ).ensureRemoteCover(
      deriveThumbnailCacheKey(_coverUrl),
      _coverUrl,
    );
    expect(await remote, isNotNull);

    final rejectedKey = deriveThumbnailCacheKey('not an image');
    final rejected = await cache.store(rejectedKey, (path) async {
      await File(path).writeAsString('not an image');
      return true;
    });
    expect(rejected, isNull);
    expect(
      await File(p.join(covers.path, '$rejectedKey.jpg')).exists(),
      isFalse,
    );
  });

  test('rejects keys that could escape the cover directory', () async {
    final cache = RecentThumbCache(dataDir: dataDir);
    expect(await cache.store('../../escape', (_) async => true), isNull);
    expect(await cache.store(r'..\escape', (_) async => true), isNull);
    expect(await cache.ensureRemoteCover('..\\escape', _coverUrl), isNull);
  });

  testWidgets('downsamples oversized covers off-thread and reuses them', (
    tester,
  ) async {
    final cache = RecentThumbCache(dataDir: dataDir, maxImageDimension: 64);
    final source = await tester.runAsync(() => _renderPng(192, 96));
    expect(source, isNotNull);
    final key = deriveThumbnailCacheKey('large cover');
    final stored = await tester.runAsync(
      () => cache.store(key, (path) async {
        await File(path).writeAsBytes(source!, flush: true);
        return true;
      }),
    );
    expect(stored, isNotNull);
    expect(stored!.path, endsWith('$key.jpg'));

    final bytes = (await tester.runAsync(stored.readAsBytes))!;
    expect(
      bytes.take(8),
      <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
    );
    final size = await tester.runAsync(() => _decodeSize(bytes));
    expect(size?.width, 64);
    expect(size?.height, 32);

    var encoderCalls = 0;
    final again = await tester.runAsync(
      () => cache.store(key, (_) async {
        encoderCalls++;
        return false;
      }),
    );
    expect(again?.path, stored.path);
    expect(encoderCalls, 0);
  });

  test('wake lock applies, idles and disposes idempotently', () {
    final backend = _RecordingWakeLockBackend();
    final lock = Win32WakeLock(backend: backend);

    expect(lock.setPlaybackActive(true), isTrue);
    expect(backend.flags, <int>[Win32WakeLock.playbackFlags]);
    expect(lock.isActive, isTrue);
    expect(lock.setPlaybackActive(true), isTrue);
    expect(backend.flags, hasLength(1));

    expect(lock.setPlaybackActive(false), isTrue);
    expect(backend.flags.last, Win32WakeLock.continuousFlags);
    expect(backend.flags, hasLength(2));

    lock.dispose();
    lock.dispose();
    expect(backend.flags, hasLength(2));
    expect(lock.setPlaybackActive(true), isTrue);
    expect(backend.flags, hasLength(2));
  });

  test('wake lock dispose releases an active request exactly once', () {
    final backend = _RecordingWakeLockBackend();
    final lock = Win32WakeLock(backend: backend);
    expect(lock.setPlaybackActive(true), isTrue);
    lock.dispose();
    expect(backend.flags, <int>[
      Win32WakeLock.playbackFlags,
      Win32WakeLock.continuousFlags,
    ]);

    final idle = Win32WakeLock(backend: _RecordingWakeLockBackend());
    idle.dispose();
    expect(idle.isActive, isFalse);
  });

  test('wake lock fails open when the platform call fails', () {
    final backend = _RecordingWakeLockBackend(fail: true);
    final lock = Win32WakeLock(backend: backend);
    expect(lock.setPlaybackActive(true), isFalse);
    expect(lock.isActive, isFalse);
    expect(lock.setPlaybackActive(true), isFalse);
    expect(backend.flags, hasLength(2));
    lock.dispose();
    expect(backend.flags, hasLength(2));
  });

  test('Windows subtitle scan paths use semicolons, never colons', () {
    expect(
      LibmpvPlanBPlayerBackend.subFilePaths(isWindows: true),
      'Subs;Subtitles;字幕',
    );
    expect(
      LibmpvPlanBPlayerBackend.subFilePaths(isWindows: true).split(';'),
      <String>['Subs', 'Subtitles', '字幕'],
    );
    expect(
      LibmpvPlanBPlayerBackend.subFilePaths(isWindows: true).contains(':'),
      isFalse,
    );
    expect(
      LibmpvPlanBPlayerBackend.subFilePaths(isWindows: false),
      'Subs:Subtitles:字幕',
    );
  });

  test('LocalHomeShelfCoordinator exposes entries and delegates open/remove', () async {
    final store = LocalWatchHistoryStore(persistToDisk: false);
    final entry = _episode('Frieren', 1);
    await store.upsert(entry);
    final opened = <String>[];
    var changed = 0;
    final coordinator = LocalHomeShelfCoordinator(
      historyStore: store,
      openEntry: (entry) async => opened.add(entry.locator),
      onChanged: () => changed++,
    );

    expect(coordinator.entries.map((entry) => entry.locator), <String>[
      entry.locator,
    ]);
    await coordinator.open(coordinator.entries.single);
    expect(opened, <String>[entry.locator]);
    await coordinator.remove(entry.locator);
    expect(coordinator.entries, isEmpty);
    expect(changed, 1);
  });

  testWidgets('home landing slot rebuilds from appearance and thumbnails', (
    tester,
  ) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final appearance = ValueNotifier<AppearancePreferences>(
      AppearancePreferences.defaults,
    );
    final thumbnails = ValueNotifier<Map<String, File>>(const {});
    addTearDown(appearance.dispose);
    addTearDown(thumbnails.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeLandingSlot(
          controller: controller,
          appearance: appearance,
          thumbnails: thumbnails,
          brandMarkKey: GlobalKey(),
          hideBrandMark: false,
          onOpenControlCenter: () {},
        ),
      ),
    );
    EmptyStageHome home() =>
        tester.widget<EmptyStageHome>(find.byType(EmptyStageHome));

    expect(home().backgroundTexture, HomeBackgroundTexture.precisionGrid);
    appearance.value = const AppearancePreferences(
      backgroundTexture: HomeBackgroundTexture.pure,
    );
    await tester.pump();
    expect(home().backgroundTexture, HomeBackgroundTexture.pure);
    expect(home().thumbnails, isEmpty);

    final file = File(p.join(covers.path, 'manual.jpg'));
    await tester.runAsync(() async {
      await covers.create(recursive: true);
      await file.writeAsBytes(_jpeg);
    });
    thumbnails.value = <String, File>{'manual': file};
    await tester.pump();
    expect(home().thumbnails['manual']?.path, file.path);
    expect(tester.takeException(), isNull);
  });
}

class _RecordingWakeLockBackend implements WakeLockBackend {
  _RecordingWakeLockBackend({this.fail = false});

  final bool fail;
  final List<int> flags = <int>[];

  @override
  bool setExecutionState(int flags) {
    this.flags.add(flags);
    return !fail;
  }
}