import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/library_cover_resolver.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';

final class _Decoder implements ThumbnailFrameDecoder {
  final calls = <int>[];
  int opens = 0;
  int black = 1;
  @override
  bool isOpen = false;
  @override
  Future<bool> open(String locator) async {
    opens++;
    return isOpen = true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
    bool exact = true,
  }) async {
    calls.add(position.inMilliseconds);
    final bytes = Uint8List(width * height * 4);
    if (calls.length > black) bytes.fillRange(0, bytes.length ~/ 2, 200);
    return bytes;
  }

  @override
  Future<void> close() async => isOpen = false;
  @override
  Future<void> dispose() => close();
}

List<int> _uint(int n) => (ByteData(4)..setUint32(0, n)).buffer.asUint8List();

List<int> _movie(int ms, {int scale = 1000}) => [
  ..._uint(12), ...'ftypisom'.codeUnits,
  ..._uint(128), ...'mdat'.codeUnits, ...List.filled(120, 0),
  ..._uint(36), ...'moov'.codeUnits,
  ..._uint(28), ...'mvhd'.codeUnits,
  ...List.filled(12, 0), ..._uint(scale), ..._uint(ms),
];

List<int> _matroska(num duration, {int scale = 1000000}) => [
  0x1a, 0x45, 0xdf, 0xa3, 0x80,
  0x18, 0x53, 0x80, 0x67, 0xff,
  0x15, 0x49, 0xa9, 0x66, 0x93,
  0x44, 0x89, 0x88,
  ...(ByteData(8)..setFloat64(0, duration.toDouble())).buffer.asUint8List(),
  0x2a, 0xd7, 0xb1, 0x84, ..._uint(scale),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Decoder decoder;
  late LibraryCoverResolver resolver;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('still-bounds-');
    decoder = _Decoder();
    resolver = LibraryCoverResolver(
      thumbCache: RecentThumbCache(
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      ),
      frameDecoder: decoder,
    );
  });
  tearDown(() async {
    await resolver.dispose();
    await root.delete(recursive: true);
  });

  Future<ResolvedLibraryCover> read(
    File file, {
    String work = 'w',
    bool extract = true,
  }) => resolver.resolveFrameThumbnail(LibraryCoverRequest(
    seriesCanonicalId: work,
    seriesTitle: 'Test',
    localVideoPath: file.path,
    cacheKeySeed: '["episode_still_v1","ep1","s",1,2]',
    allowRemoteFetch: false,
    allowFrameExtraction: extract,
  ));

  test('known duration never samples EOF, including sub-millisecond clips', () {
    for (final us in [1, 999, 1000, 2000, 3000, 4000, 8000, 11111]) {
      final duration = Duration(microseconds: us);
      final positions = resolver.buildSamplePositions(mediaDuration: duration);
      expect(positions, isNotEmpty);
      expect(positions.toSet(), hasLength(positions.length));
      expect(positions.map((p) => p.inMicroseconds), everyElement(inInclusiveRange(0, us - 1)));
    }
  });

  for (final minutes in [4, 7, 11, 15, 24]) {
    final ms = minutes * 60000;
    for (final ext in ['mp4', 'mkv']) {
      test('$minutes min $ext cold, parallel, black retry and cache only', () async {
        final bytes = ext == 'mp4' ? _movie(ms) : _matroska(ms ~/ 2, scale: 2000000);
        final file = await File('${root.path}/a.$ext').writeAsBytes(bytes);
        expect((await read(file, extract: false)).file, isNull);
        final hits = await Future.wait([read(file), read(file)]);
        final warm = await read(file, extract: false);
        debugPrint('$minutes $ext sampleMs=${decoder.calls} opens=${decoder.opens} warm=${warm.source}');
        expect(decoder.calls, [ms ~/ 4, ms * 2 ~/ 5]);
        expect(hits.first.file, isNotNull);
        expect(hits.last.file?.path, hits.first.file?.path);
        expect(warm.file?.path, hits.first.file?.path);
        expect(decoder.opens, 1);
        expect(decoder.isOpen, isFalse);
      });
    }
  }

  test('untrusted lengths sample zero only and never persist black frames', () async {
    decoder.black = 999;
    final broken = [
      <int>[], [1], _movie(20).sublist(0, 175),
      _movie(100, scale: 0), _movie(0xffffffff),
      _movie(20)..setRange(12, 16, _uint(0xfffffff0)),
      _matroska(10).sublist(0, 23), _matroska(10, scale: 0),
      _matroska(double.nan), _matroska(double.infinity), _matroska(1e35),
      _matroska(-1), _matroska(12)..[4] = 0,
    ];
    for (final (i, bytes) in broken.indexed) {
      final file = await File('${root.path}/$i').writeAsBytes(bytes);
      expect((await read(file)).file, isNull);
      expect((await read(file, extract: false)).file, isNull);
    }
    expect(decoder.calls, List.filled(broken.length, 0));
  });

  test('same seed cannot leak between works or alternate paths', () async {
    decoder.black = 0;
    final a = await File('${root.path}/a').writeAsBytes([1]);
    final b = await File('${root.path}/b').writeAsBytes([2]);
    final hit = await read(a);
    expect(hit.file, isNotNull);
    expect((await read(a, work: 'v')).file?.path, isNot(hit.file?.path));
    expect((await read(b)).file?.path, isNot(hit.file?.path));
    expect(decoder.opens, 3);
  });
}
