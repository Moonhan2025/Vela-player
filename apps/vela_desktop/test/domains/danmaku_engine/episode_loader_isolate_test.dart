import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_parser.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

String _sample(int count, {required bool xml}) {
  final body = StringBuffer(xml ? '<i>' : '[');
  for (var i = 0; i < count; i++) {
    final time = (i * 0.025 + 0.000125).toStringAsFixed(6);
    final mode = [1, 4, 5, 6][i % 4];
    final color = i * 53 % 0xFFFFFF;
    if (xml) {
      body.write('<d p="$time,$mode,24,$color">測試 &amp; $i</d>');
    } else {
      if (i > 0) body.write(',');
      body.write('{"c":"$time,$color,$mode,24","m":"測試 & $i","isSelf":${i.isEven}}');
    }
  }
  body.write(xml ? '</i>' : ']');
  return body.toString();
}

Object _fields(DanmakuComment c) =>
    (c.id, c.sourceId, c.timestamp, c.text, c.mode, c.colorArgb, c.fontSize, c.isSelf);

// The next event runs after the read continuation submits the worker but
// before its reply. No sleeps or assumptions about disk/worker speed.
class _SwitchingFile extends Fake implements File {
  _SwitchingFile(this.bytes, this.afterRead);
  final Uint8List bytes;
  final void Function() afterRead;

  @override
  Future<Uint8List> readAsBytes() async {
    Timer.run(afterRead);
    return bytes;
  }
}

void main() {
  late Directory dir;
  late VelaDanmakuPipeline pipeline;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela_local_decode_');
    pipeline = VelaDanmakuPipeline(userDanmakuDir: dir.path);
    await pipeline.updateFilter(
      pipeline.filterConfig.copyWith(
        scriptMode: DanmakuScriptMode.original,
        dedupStrength: DanmakuDedupStrength.off,
        burstClusterEnabled: false,
      ),
    );
  });

  tearDown(() async {
    await pipeline.dispose();
    await dir.delete(recursive: true);
  });

  for (final xml in [true, false]) {
    final ext = xml ? 'xml' : 'json';
    for (final count in [1000, 5000, 20000, 50000]) {
      test('local $ext $count rows match all synchronous parser fields', () async {
        final raw = _sample(count, xml: xml);
        final expected = xml
            ? DanmakuParser.parseXml(raw, sourceId: 'local_sidecar')
            : DanmakuParser.parseJson(raw, sourceId: 'local_sidecar');
        expect(expected, hasLength(count));
        final file = await File('${dir.path}/episode.$ext').writeAsString(raw);
        final result = await pipeline.loadLocalOnly(
          episodeKey: 's1e1',
          localSidecarPath: file.path,
        );
        expect(result.totalMergedCount, count);
        for (var i = 0; i < count; i++) {
          if (_fields(pipeline.mergedComments[i]) != _fields(expected[i])) {
            fail('row $i differs from the synchronous parser');
          }
        }
      });
    }
  }

  test('two unfinished decodes cannot replace a third episode', () async {
    final first = utf8.encode(_sample(20000, xml: true));
    final second = utf8.encode(_sample(50000, xml: false));
    final third = await File('${dir.path}/third.json')
        .writeAsString('[{"timestampMs":15,"text":"third"}]');
    final done = Completer<void>();
    late Future<DanmakuLoadResult> pending;
    final stale = IOOverrides.runZoned(
      () => pipeline.loadLocalOnly(episodeKey: 's1e1', localSidecarPath: 'one.xml'),
      createFile: (path) => switch (path) {
        'one.xml' => _SwitchingFile(first, () {
          pending = pipeline.loadForEpisode(
            episodeKey: 's1e2',
            localSidecarPath: 'two.json',
            querySidecarApi: false,
          );
        }),
        'two.json' => _SwitchingFile(second, () async {
          await pipeline.loadLocalOnly(episodeKey: 's1e3', localSidecarPath: third.path);
          done.complete();
        }),
        _ => third,
      },
    );
    await done.future;
    for (final result in await Future.wait([stale, pending])) {
      expect(result.sources, isEmpty);
      expect(result.totalMergedCount, 0);
    }
    expect(pipeline.mergedComments.single.text, 'third');
    expect(pipeline.currentSources.single.label, 'third.json');
  });

  test('a rebind during import invalidates the read before installation', () async {
    final bytes = utf8.encode(_sample(20000, xml: true));
    final imported = await IOOverrides.runZoned(
      () => pipeline.attachLocalDanmakuFile('import.xml'),
      createFile: (_) => _SwitchingFile(bytes, pipeline.advanceBindingRevision),
    );
    expect(pipeline.currentFence.bindingRevision, 1);
    expect(imported, isNull);
    expect(pipeline.currentSources, isEmpty);
    expect(pipeline.mergedComments, isEmpty);
  });

  test('small manual imports retain strict UTF-8 and the original XML fallback', () async {
    final bad = await File('${dir.path}/bad.json')
        .writeAsBytes([...utf8.encode('[{"timestampMs":1,"text":"'), 0xff, ...utf8.encode('"}]')]);
    expect(await pipeline.attachLocalDanmakuFile(bad.path), isNull);
    final xml = await File('${dir.path}/ok.XML').writeAsString('<i><d p="2,1,25,1">A & B</d></i>');
    final info = await pipeline.attachLocalDanmakuFile(xml.path);
    expect(info?.commentCount, 1);
    expect(pipeline.mergedComments.single.text, 'A & B');
  });
}
