import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';

const _still = 'https://image.tmdb.org/t/p/w500/e8.png';
const _poster = 'https://lain.bgm.tv/poster.png';
const _bad = [137, 80, 78, 71];

void main() {
  late StreamCoverCache cache;
  late List<int> png;
  final sent = <String>[], decoded = <String>[], failed = <String>[];
  late Future<List<int>> Function(String) source;

  setUp(() async {
    for (final events in [sent, decoded, failed]) { events.clear(); }
    final image = await createTestImage(width: 16, height: 9);
    png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    source = (url) async => url == _still ? _bad : png;
    final root = Directory.systemTemp.createTempSync('still-decode-');
    final original = StreamCoverCache.instance;
    cache = StreamCoverCache.instance = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      clientFactory: () async => MockClient((r) async {
        final url = r.url.toString();
        sent.add(url);
        return http.Response.bytes(await source(url), 200, headers: {'content-type': 'image/png'});
      }),
    );
    addTearDown(() => root.delete(recursive: true));
    addTearDown(cache.close);
    addTearDown(() => StreamCoverCache.instance = original);
  });

  Future<void> show(WidgetTester t, [List<String> urls = const []]) => t.pumpWidget(
    Directionality(textDirection: TextDirection.ltr, child: Wrap(children: [
      for (final url in urls)
        SizedBox(width: 160, height: 90, child: StreamCoverImage(
          url: url, workKey: url == _poster ? 'work' : null, showRim: false,
          onDecoded: (_) => decoded.add(url), onFailure: () => failed.add(url),
        )),
    ])),
  );
  Future<void> until(WidgetTester t, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(done(), isTrue, reason: 'sent=$sent decoded=$decoded failed=$failed');
  }

  testWidgets('bad still retries once, warm remount is quiet, recovers after 15s', (t) async {
    await show(t, [_still]);
    await until(t, () => failed.isNotEmpty);
    expect(sent, [_still, _still]);
    expect(cache.peek(_still), isNull);
    await show(t);
    await show(t, [_still, _poster]);
    await until(t, () => failed.length == 2 && decoded.isNotEmpty);
    await show(t);
    // ignore: avoid_print
    print('bad PNG cold=2 warm=${sent.where((url) => url == _still).length - 2}');
    expect(sent, [_still, _still, _poster]);
    expect(decoded, [_poster]);
    source = (_) async => png;
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(seconds: 12));
      expect(await cache.resolve(_still), isNull);
      await Future<void>.delayed(const Duration(seconds: 3));
    });
    await show(t, [_still]);
    await until(t, () => decoded.contains(_still));
    expect(sent, [_still, _still, _poster, _still]);
    await show(t);
  });

  testWidgets('shared bad disk file heals once for concurrent poster readers', (t) async {
    source = (_) async => _bad;
    expect((await t.runAsync(() => cache.resolve(_poster)))!.readAsBytesSync(), _bad);
    sent.clear();
    source = (_) async => png;
    await show(t, [_poster, _poster]);
    await until(t, () => decoded.length == 2);
    expect(sent, [_poster]);
    expect(failed, isEmpty);
    expect(cache.peek(_poster)!.readAsBytesSync(), png);
    await show(t);
  });

  for (final switchUrl in [true, false]) {
    testWidgets('late bad response ignored after ${switchUrl ? "URL switch" : "dispose"}', (t) async {
      final late = Completer<List<int>>();
      source = (url) async => url == _still ? late.future : png;
      await show(t, [_still]);
      await until(t, () => sent.isNotEmpty);
      if (!switchUrl) await show(t);
      await show(t, [_poster]);
      late.complete(_bad);
      await until(t, () => decoded.isNotEmpty);
      expect(decoded, [_poster]);
      expect(sent, [_still, _poster]);
      expect(failed, isEmpty);
      expect(cache.peek(_still), isNull);
      await show(t);
    });
  }
}
