import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaNetworkSettingsStore;
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/proxy_transport.dart';
import 'package:vela_desktop/src/media/bangumi/request_transport.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';

const _list = 'graphql.anilist.co';
const _zip = 'api.ani.zip';
String _url(int n) => 'https://image.tmdb.org/t/p/w500/$n.png';

http.Response _reply(Object data) => http.Response(jsonEncode(data), 200);

http.Response _catalog(http.Request request) => request.url.host == _list
    ? _reply({
        'data': {
          'Page': {
            'media': [
              {
                'id': 11,
                'title': {'native': 'Fixture'},
              },
            ],
          },
        },
      })
    : _reply({
        'episodes': {
          for (var n = 1; n <= 12; n++)
            '$n': {'seasonNumber': 1, 'episodeNumber': n, 'image': _url(n)},
        },
      });

Future<Map<int, String>> _read(HttpBangumiSearchClient client) => client.fetchEpisodeStills(
  42,
  name: 'Fixture',
  seasonNumber: 1,
  episodeCount: 12,
  catalogComplete: true,
  airDates: {for (var n = 1; n <= 12; n++) n: null},
);

BangumiRequests _requests(http.Client client, {int timeoutMs = 2000}) => BangumiRequests(
  BangumiProxyTransport(
    client: client,
    explicitBaseUrl: null,
    readBaseUrl: () => BangumiProxyTransport.defaultRoot,
    isOfficial: () => true,
    allowsUri: (_) => true,
    requestTimeout: () => Duration(milliseconds: timeoutMs),
    parseCandidate: (_) => null,
  ),
);

http.AbortableRequest _request(String host, [Future<void>? stop]) =>
    http.AbortableRequest(host == _list ? 'POST' : 'GET', Uri.https(host), abortTrigger: stop);

final class _Hanging extends http.BaseClient {
  int sent = 0, active = 0;
  final started = Completer<void>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sent++;
    active++;
    if (!started.isCompleted) started.complete();
    await (request as http.AbortableRequest).abortTrigger;
    active--;
    throw http.RequestAbortedException(request.url);
  }
}

StreamCoverCache _cache(http.Client client) {
  final root = Directory.systemTemp.createTempSync('still-policy-');
  addTearDown(() => root.delete(recursive: true));
  final cache = StreamCoverCache(
    dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
    resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
    clientFactory: () async => client,
  );
  addTearDown(cache.close);
  return cache;
}

Future<Uint8List> _png(int n) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(ui.Color(0xff665500 + n), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(160, 90);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return bytes!.buffer.asUint8List();
}

void main() {
  for (final origin in [false, true]) {
    final cap = origin ? 64 : 256;
    for (final expired in [true, false]) {
      test('cover table cap=$cap expired=$expired evicts only under live pressure', () async {
        String key(int i, [String path = 'a']) => 'https://img$i.example/$path.jpg';
        final hosts = <String>[];
        final cache = _cache(MockClient((r) async {
          hosts.add(r.url.host);
          final short = expired && r.url.host == 'img1.example';
          if (!origin && !short) return http.Response('', 503);
          return http.Response('', 429, headers: {'retry-after': short ? '1' : '30'});
        }));
        for (var i = 0; i < cap; i++) {
          expect(await cache.resolve(key(i)), isNull);
        }
        if (expired) await Future<void>.delayed(const Duration(milliseconds: 1050));
        await cache.resolve(key(cap));
        expect(hosts, hasLength(cap + 1));
        await cache.resolve(key(0, origin ? 'b' : 'a'));
        final first = hosts.where((h) => h == 'img0.example').length;
        // ignore: avoid_print
        print('cap=$cap expired=$expired sent=${cap + 1}->${hosts.length} first=$first');
        expect(first, expired ? 1 : 2);
        expect(hosts, hasLength(cap + (expired ? 1 : 2)));
        if (expired) {
          await cache.resolve(key(1));
          expect(hosts.where((h) => h == 'img1.example'), hasLength(2));
        }
      });
    }
  }

  for (final close in [false, true]) {
    test('cover table reset on ${close ? "close" : "network revision"}', () async {
      final original = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = original);
      final store = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
      var sent = 0;
      final cache = _cache(MockClient((r) async {
        sent++;
        return http.Response('', 429, headers: {'retry-after': '30'});
      }));
      await cache.resolve(_url(1));
      await cache.resolve(_url(2));
      expect(sent, 1);
      if (close) {
        cache.close();
      } else {
        await store.update(store.value);
      }
      await cache.resolve(_url(1));
      expect(sent, 2);
    });
  }

  test('cover table respects zero and retains the later concurrent origin deadline', () async {
    final started = Completer<void>(), release = Completer<void>();
    var sent = 0;
    final cache = _cache(MockClient((r) async {
      sent++;
      if (sent == 2) {
        started.complete();
        await release.future;
        return http.Response('', 429, headers: {'retry-after': '0'});
      }
      return http.Response('', 429, headers: {'retry-after': sent == 1 ? '0' : '30'});
    }));
    await cache.resolve(_url(1));
    final late = cache.resolve(_url(1));
    await started.future;
    await cache.resolve(_url(2));
    release.complete();
    await late;
    await cache.resolve(_url(3));
    expect(sent, 3);
  });

  test('HTTP-date and malformed Retry-After remain bounded', () {
    final now = DateTime.now().toUtc();
    for (final value in [
      HttpDate.format(now.add(const Duration(seconds: 30))),
      'not-an-http-date',
      '-1',
      '9223372036854775807',
    ]) {
      final budget = BangumiBudget()..throttle(value);
      expect(budget.throttled, isTrue, reason: value);
    }
    expect((BangumiBudget()..throttle('0')).throttled, isFalse);
  });

  test('late 429 after last reader exits cannot throttle the next visit', () async {
    final started = Completer<void>();
    final stop = Completer<void>();
    final release = Completer<void>();
    var calls = 0;
    final requests = _requests(MockClient((r) async {
      if (++calls == 1) {
        started.complete();
        await release.future;
        return http.Response('', 429);
      }
      return _reply({'ok': true});
    }));
    final obsolete = requests.stillJson(_request(_zip, stop.future));
    await started.future;
    stop.complete();
    await Future<void>.delayed(Duration.zero);
    release.complete();
    expect(await obsolete, isNull);
    await Future<void>.delayed(Duration.zero);
    expect(await requests.stillJson(_request(_zip)), {'ok': true});
    expect(calls, 2);
  });
  for (final host in [_list, _zip]) {
    test('429 at $host blocks only its own source, then recovers', () async {
      final calls = <String>[];
      final requests = _requests(MockClient((request) async {
        calls.add(request.url.host);
        return calls.length == 1
            ? http.Response('', 429, headers: {'retry-after': '1'})
            : _reply({'ok': true});
      }));
      final other = host == _list ? _zip : _list;
      expect(await requests.stillJson(_request(host)), isNull);
      expect(await requests.stillJson(_request(host)), isNull);
      expect(await requests.stillJson(_request(other)), {'ok': true});
      expect(calls, [host, other]);
      await Future<void>.delayed(const Duration(milliseconds: 1050));
      expect(await requests.stillJson(_request(host)), {'ok': true});
      expect(calls, [host, other, host]);
    });

    for (final fault in ['offline', '503', 'invalid']) {
      test('$host $fault does not cache absence', () async {
        var attempts = 0;
        final client = HttpBangumiSearchClient(client: MockClient((request) async {
          if (request.url.host == host && ++attempts == 1) {
            if (fault == 'offline') throw const SocketException('offline');
            return http.Response('!', fault == '503' ? 503 : 200);
          }
          return _catalog(request);
        }));
        expect(await _read(client), isEmpty);
        expect(await _read(client), hasLength(12));
        expect(attempts, 2);
      });
    }
  }

  test('valid empty directory expires independently of transport backoff', () async {
    var now = DateTime.utc(2026);
    var calls = 0;
    final client = HttpBangumiSearchClient(clock: () => now, client: MockClient((request) async {
      if (request.url.host == _zip && ++calls == 1) return _reply({'episodes': <String, Object>{}});
      return _catalog(request);
    }));
    expect(await _read(client), isEmpty);
    expect(await _read(client), isEmpty);
    expect(calls, 1);
    now = now.add(const Duration(minutes: 15));
    expect(await _read(client), hasLength(12));
    expect(calls, 2);
  });

  test('two occupied AniList slots leave AniZip available, per-source cap two', () async {
    final release = Completer<void>();
    final full = Completer<void>();
    var active = 0, peak = 0;
    final requests = _requests(MockClient((request) async {
      if (request.url.host == _list) {
        active++;
        if (active > peak) peak = active;
        if (active == 2 && !full.isCompleted) full.complete();
        await release.future;
        active--;
      }
      return _reply({'ok': true});
    }));
    final stalled = Future.wait([for (var i = 0; i < 12; i++) requests.stillJson(_request(_list))]);
    await full.future;
    final result = await requests.stillJson(_request(_zip))
        .timeout(const Duration(milliseconds: 300), onTimeout: () => null);
    release.complete();
    await stalled;
    expect(peak, 2);
    expect(active, 0);
    expect(result, {'ok': true});
  });

  test('metadata deadline aborts underlying request', () async {
    final client = _Hanging();
    final requests = _requests(client, timeoutMs: 50);
    await requests.stillJson(_request(_zip, Completer<void>().future));
    await Future<void>.delayed(Duration.zero);
    expect(client.sent, 1);
    expect(client.active, 0);
  });

  test('cancel all 12 queued and active images without publishing or refetching', () async {
    final client = _Hanging();
    final cache = _cache(client);
    final stop = StreamRequestCancellation();
    final jobs = [
      for (var n = 1; n <= 12; n++) cache.resolve(_url(n), still: true, cancellation: stop),
    ];
    await client.started.future;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    stop.cancel();
    expect(await Future.wait(jobs), everyElement(isNull));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // ignore: avoid_print
    print('cancel total=12 sent=${client.sent} remaining=${client.active}');
    expect(client.sent, inInclusiveRange(1, 4));
    expect(client.active, 0);
    for (var n = 1; n <= 12; n++) {
      expect(cache.peek(_url(n)), isNull);
    }
  });

  test('image origin respects 429 without poisoning sibling or retry', () async {
    final png = await _png(1);
    var calls = 0;
    final cache = _cache(MockClient((r) async => ++calls == 1
        ? http.Response('', 429, headers: {'retry-after': '1'})
        : http.Response.bytes(png, 200, headers: {'content-type': 'image/png'})));
    expect(await cache.resolve(_url(1)), isNull);
    expect(await cache.resolve(_url(2)), isNull);
    expect(await cache.resolve('https://other.example/2.jpg', still: true), isNotNull);
    expect(calls, 2);
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    expect(await cache.resolve(_url(1)), isNotNull);
    expect(await cache.resolve(_url(2)), isNotNull);
    expect(calls, 4);
  });

  test('stale decode cannot delete a disk replacement before the next resolve', () async {
    final cache = _cache(MockClient((r) async =>
        http.Response.bytes([1, 2, 3, 4], 200, headers: {'content-type': 'image/png'})));
    final old = (await cache.resolve(_url(1)))!;
    final png = await _png(1);
    await File('${old.path}.new').writeAsBytes(png).then((f) => f.rename(old.path));
    await cache.evict(_url(1), failedFile: old);
    expect(old.readAsBytesSync(), png);
    expect((await cache.resolve(_url(1)))!.readAsBytesSync(), png);
  });

  test('stale decode cannot cool a replacement, a new reader or a new revision', () async {
    final original = VelaNetworkSettingsStore.instance;
    addTearDown(() => VelaNetworkSettingsStore.instance = original);
    final store = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    var sent = 0;
    final cache = _cache(MockClient((r) async {
      sent++;
      return http.Response.bytes([1, 2, 3, 4], 200, headers: {'content-type': 'image/png'});
    }));
    final url = _url(1);
    Future<void> cool(File file) => cache.evict(url, failedFile: file, recordDecodeFailureCooldown: true);
    final old = (await cache.resolve(url))!;
    final png = await _png(2);
    await File('${old.path}.new').writeAsBytes(png).then((f) => f.rename(old.path));
    await cool(old);
    final current = (await cache.resolve(url))!;
    expect(current.readAsBytesSync(), png);
    expect(current, isNot(same(old)));
    await cool(old);
    expect(cache.peek(url), same(current));
    await store.update(store.value);
    cache.syncNetwork();
    await cool(current);
    expect(current.readAsBytesSync(), png);
    final fresh = (await cache.resolve(url))!;
    final reader = cache.resolve(url);
    final eviction = cool(fresh);
    expect(cache.peek(url), isNull);
    expect(await reader, isNull);
    await eviction;
    await fresh.writeAsBytes([1, 2, 3, 4]); // Simulate a locked file surviving deletion.
    expect(await cache.resolve(url), isNull);
    expect(sent, 1);
    await store.update(store.value);
    expect(await cache.resolve(url), isNotNull);
  });

  test('truncated cache is replaced by one shared fetch', () async {
    final png = await _png(1);
    var calls = 0;
    final cache = _cache(MockClient((r) async {
      calls++;
      return http.Response.bytes(png, 200, headers: {'content-type': 'image/png'});
    }));
    final file = (await cache.resolve(_url(1)))!;
    await file.writeAsBytes([]);
    final files = await Future.wait([cache.resolve(_url(1)), cache.resolve(_url(1))]);
    expect(calls, 2);
    expect(files.first, same(files.last));
    expect(await files.first!.readAsBytes(), png);
  });

  test('12 distinct stills, cold and warm, decode and request accounting', () async {
    final pngs = {for (var i = 1; i <= 12; i++) _url(i): await _png(i)};
    for (var trial = 1; trial <= 10; trial++) {
      var metadata = 0, images = 0, active = 0, peak = 0;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        metadata++;
        return _catalog(r);
      }));
      final watch = Stopwatch();
      final queue = <int>[], source = <int>[];
      int us() => watch.elapsedMicroseconds;
      final cache = _cache(MockClient((request) async {
        final sent = us();
        queue.add(sent);
        images++;
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        active--;
        source.add(us() - sent);
        return http.Response.bytes(pngs[request.url.toString()]!, 200, headers: {'content-type': 'image/png'});
      }));
      for (final cold in [true, false]) {
        final decode = <int>[], ready = <int>[];
        watch..reset()..start();
        final rows = await _read(client);
        final listed = us();
        expect(rows, {for (var n = 1; n <= 12; n++) n: _url(n)});
        await Future.wait(rows.values.map((url) async {
          final file = (await cache.resolve(url))!;
          final bytes = await file.readAsBytes();
          final start = us();
          final codec = await ui.instantiateImageCodec(bytes);
          final frame = await codec.getNextFrame();
          ready.add(us());
          decode.add(ready.last - start);
          expect(frame.image.width, 160);
          frame.image.dispose();
          codec.dispose();
        }));
        expect(ready, hasLength(12));
        expect(metadata, cold ? 2 : 0);
        expect(images, cold ? 12 : 0);
        expect(peak, lessThanOrEqualTo(4));
        expect(active, 0);
        // ignore: avoid_print
        print('stillSample ${jsonEncode({
          'trial': trial, 'cold': cold, 'metadata': metadata, 'images': images,
          'peak': peak, 'listedUs': listed, 'readyUs': ready, 'decodeUs': decode,
          'beforeSendUs': queue.map((v) => v - listed).toList(), 'sourceUs': source,
        })}');
        metadata = images = peak = 0;
        queue.clear();
        source.clear();
      }
    }
  });

  testWidgets('warm cache presents all 12 episode images through StreamCoverImage', (tester) async {
    final original = StreamCoverCache.instance;
    addTearDown(() => StreamCoverCache.instance = original);
    final pngs = <String, Uint8List>{};
    var calls = 0;
    final cache = StreamCoverCache.instance = _cache(MockClient((r) async {
      calls++;
      return http.Response.bytes(pngs[r.url.toString()]!, 200, headers: {'content-type': 'image/png'});
    }));
    await tester.runAsync(() async {
      for (var n = 1; n <= 12; n++) {
        pngs[_url(n)] = await _png(n);
        await cache.resolve(_url(n));
      }
    });
    expect(calls, 12);
    final watch = Stopwatch()..start();
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Wrap(children: [
        for (var n = 1; n <= 12; n++)
          SizedBox(
            width: 160,
            height: 90,
            child: StreamCoverImage(url: _url(n), cacheWidth: 160, showRim: false),
          ),
      ]),
    ));
    int? first;
    var displayed = 0;
    for (var i = 0; i < 100 && displayed < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
      displayed = tester.widgetList<RawImage>(find.byType(RawImage)).where((i) => i.image != null).length;
      if (displayed > 0) first ??= watch.elapsedMicroseconds;
    }
    // ignore: avoid_print
    print('warmWidget displayed=$displayed firstUs=$first lastUs=${watch.elapsedMicroseconds}');
    expect(displayed, 12);
    expect(calls, 12);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
