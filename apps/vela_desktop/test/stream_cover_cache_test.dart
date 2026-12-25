import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';

final class _CoverTrackingClient extends http.BaseClient {
  _CoverTrackingClient(this.onSend);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  onSend;
  int sends = 0;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sends++;
    return onSend(request);
  }

  @override
  void close() {
    closed = true;
  }
}

ResolvedProxy _systemProxy(String host, int port) => ResolvedProxy(
  source: ProxyResolutionSource.windowsRegistry,
  proxyUri: Uri.parse('http://$host:$port'),
  displayLabel: '系统代理',
  diagnosticMode: DiagnosticProxyMode.system,
);

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/l5V2WQAAAABJRU5ErkJggg==',
);

void main() {
  test('untrusted artwork cannot reach local servers or send userinfo', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force:true));
    var hits = 0;
    server.listen((r) {
      hits++;
      r.response.headers.contentType = ContentType('image', 'png');
      r.response.add(_png);
      r.response.close();
    });
    final cache = StreamCoverCache(dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}));
    addTearDown(cache.close);
    for (final host in ['127.0.0.1','localhost','[::1]','viewer@127.0.0.1']) {
      expect(await cache.resolve('http://$host:${server.port}/still.jpg'),isNull);
    }
    expect(hits,0);
    final isolated = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
        allowInsecureHttp: true,
      ),
    );
    addTearDown(isolated.close);
    expect(await isolated.resolve('http://127.0.0.1:${server.port}/still.jpg'),isNotNull);
    expect(hits,1);
  });

  test('artwork validates mirror, DNS and redirects before sending', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final hits = <Uri>[];
    final cache = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      resolveHostForTesting: (host) async => [
        InternetAddress('8.8.8.8'),
        if (host == 'mixed.example') InternetAddress('10.0.0.1'),
      ],
      urlRewriter: (uri) => uri.path == '/mirror' ? uri.replace(host:'127.0.0.1') : uri,
      clientFactory: () async => MockClient((request) async {
        hits.add(request.url);
        final target = switch(request.url.path) {
          '/downgrade' => 'http://public.example/image.jpg',
          '/private' => 'https://192.168.1.5/image.jpg',
          '/dns' => 'https://mixed.example/image.jpg',
          '/ok' => '/image.jpg',
          _ => null,
        };
        return target == null ? http.Response.bytes(_png, 200, headers: {'content-type': 'image/png'}) :
          http.Response('',302,headers:{'location':target});
      }),
    );
    addTearDown(cache.close);
    for(final url in ['https://[::1]/a','https://169.254.169.254/b',
        'https://user@public.example/c','https://public.example/mirror',
        'https://mixed.example/d']) {
      expect(await cache.resolve(url),isNull);
    }
    expect(hits,isEmpty);
    for(final path in ['downgrade','private','dns']) {
      expect(await cache.resolve('https://public.example/$path'),isNull);
    }
    expect(await cache.resolve('https://public.example/ok'),isNotNull);
    expect(hits.map((uri)=>uri.path),['/downgrade','/private','/dns','/ok','/image.jpg']);
  });

  for (final unmount in [true, false]) {
    testWidgets('${unmount ? "unmount" : "offstage"} cancels the last StreamCoverImage reader', (
      tester,
    ) async {
      final old = StreamCoverCache.instance;
      final root = Directory.systemTemp.createTempSync('r3-cover');
      final sent = Completer<void>();
      final aborted = Completer<void>();
      final client = _CoverTrackingClient((r) async {
        sent.complete();
        await (r as http.AbortableRequest).abortTrigger;
        aborted.complete();
        throw http.RequestAbortedException();
      });
      final cache = StreamCoverCache.instance = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
        clientFactory: () async => client,
      );
      addTearDown(() async {
        StreamCoverCache.instance = old;
        cache.close();
        await root.delete(recursive: true);
      });
      Widget cover(bool visible) => MaterialApp(
        home: TickerMode(
          enabled: visible,
          child: const StreamCoverImage(url: 'https://lain.bgm.tv/a.jpg'),
        ),
      );
      await tester.pumpWidget(cover(true));
      for (var i = 0; i < 50 && !sent.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(sent.isCompleted, isTrue);
      await tester.pumpWidget(unmount ? const SizedBox() : cover(false));
      await tester.pump();
      expect(aborted.isCompleted, isTrue);
    });
  }

  test(
    'revision clears negative entries but keeps successful covers',
    () async {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      final store = VelaNetworkSettingsStore.instance =
          VelaNetworkSettingsStore(persistToDisk: false);
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      var calls = 0;
      final client = MockClient((r) async {
        calls++;
        return http.Response.bytes(
          _png,
          calls == 2 ? 503 : 200,
          headers: {'content-type': 'image/png'},
        );
      });
      final cache = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
        clientFactory: () async => client,
      );
      addTearDown(cache.close);
      const a = 'https://lain.bgm.tv/a.jpg', b = 'https://lain.bgm.tv/b.jpg';
      final hit = await cache.resolve(a);
      expect(hit, isNotNull);
      expect(await cache.resolve(b), isNull);
      expect(await cache.resolve(b), isNull);
      expect(calls, 2);
      await store.update(store.value.copyWith(proxyMode: VelaProxyMode.direct));
      expect(await cache.resolve(b), isNotNull);
      expect(cache.peek(a), same(hit));
      expect(calls, 3);
    },
  );

  test('only the last offscreen subscriber aborts a shared cover', () async {
    final root = await Directory.systemTemp.createTemp('r2-cover');
    addTearDown(() => root.delete(recursive: true));
    final sent = Completer<void>();
    final aborted = Completer<void>();
    final client = _CoverTrackingClient((request) async {
      sent.complete();
      await (request as http.AbortableRequest).abortTrigger;
      aborted.complete();
      throw http.RequestAbortedException();
    });
    final cache = StreamCoverCache(
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      clientFactory: () async => client,
    );
    addTearDown(cache.close);
    final a = StreamRequestCancellation(), b = StreamRequestCancellation();
    const url = 'https://lain.bgm.tv/pic/cover/l/1.jpg';
    final first = cache.resolve(url, cancellation: a);
    final second = cache.resolve(url, cancellation: b);
    await sent.future;
    a.cancel();
    expect(await first, isNull);
    expect(aborted.isCompleted, isFalse);
    b.cancel();
    expect(await second, isNull);
    await aborted.future.timeout(const Duration(seconds: 1));
    expect(client.sends, 1);
  });

  test('discovery cover url keeps the original high resolution asset', () {
    expect(
      streamDiscoveryCoverUrl(
        'https://lain.bgm.tv/pic/cover/l/ab/cd/123.jpg',
      ),
      'https://lain.bgm.tv/pic/cover/l/ab/cd/123.jpg',
    );
    expect(streamDiscoveryCoverUrl('  '), '');
    expect(StreamCoverCache().maxConcurrentDownloads, 6);
  });

  test('prunes oldest cached covers above the disk budget', () async {
    final root = await Directory.systemTemp.createTemp('vela-cover-prune-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final directory = Directory(data.child('stream_covers'));
    directory.createSync(recursive: true);
    final files = <File>[];
    for (var i = 0; i < 3; i++) {
      final file = File(
        '${directory.path}${Platform.pathSeparator}'
        '${i.toString().padLeft(16, '0')}.jpg',
      );
      file.writeAsBytesSync(List<int>.filled(800, i), flush: true);
      file.setLastModifiedSync(DateTime(2026, 1, 1 + i));
      files.add(file);
    }
    final cache = StreamCoverCache(dataDir: data, maxDiskBytes: 1700);
    await cache.pruneDiskNow();
    expect(files[0].existsSync(), isFalse);
    expect(files[1].existsSync(), isTrue);
    expect(files[2].existsSync(), isTrue);
  });

  test('dedupes concurrent downloads and reuses the hashed disk cache', () async {
    final root = await Directory.systemTemp.createTemp('vela-cover-cache-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    var requests = 0;
    final gate = Completer<void>();
    final client = MockClient((request) async {
      requests++;
      await gate.future;
      return http.Response.bytes(
        _png,
        200,
        headers: const <String, String>{'content-type': 'image/png'},
      );
    });
    final cache = StreamCoverCache(
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      dataDir: data,
      clientFactory: () async => client,
    );
    addTearDown(cache.close);
    const url = 'https://lain.bgm.tv/pic/cover/c/ab/cd/123.jpg';
    final first = cache.resolve(url);
    final second = cache.resolve(url);
    gate.complete();
    final results = await Future.wait(<Future<File?>>[first, second]);
    expect(requests, 1);
    expect(results[0], isNotNull);
    expect(results[1]!.path, results[0]!.path);
    expect(results[0]!.path, endsWith('${deriveThumbnailCacheKey(url)}.jpg'));
    expect(await results[0]!.readAsBytes(), _png);
    expect(cache.peek(url)?.path, results[0]!.path);

    var diskRequests = 0;
    final diskCache = StreamCoverCache(
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      dataDir: data,
      clientFactory: () async {
        diskRequests++;
        throw StateError('network should not be used on disk hit');
      },
    );
    addTearDown(diskCache.close);
    expect(diskCache.peek(url), isNull);
    final fromDisk = await diskCache.resolve(url);
    expect(diskRequests, 0);
    expect(fromDisk?.path, results[0]!.path);
  });

  test('caps concurrent cover downloads', () async {
    final root = await Directory.systemTemp.createTemp('vela-cover-limit-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    var active = 0;
    var peak = 0;
    final client = MockClient((request) async {
      active++;
      if (active > peak) peak = active;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      active--;
      return http.Response.bytes(_png, 200, headers: {'content-type': 'image/png'});
    });
    final cache = StreamCoverCache(
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      dataDir: data,
      clientFactory: () async => client,
      maxConcurrentDownloads: 2,
    );
    addTearDown(cache.close);
    final results = await Future.wait(<Future<File?>>[
      for (var i = 0; i < 6; i++)
        cache.resolve('https://lain.bgm.tv/pic/cover/c/ab/cd/$i.jpg'),
    ]);
    expect(results.every((file) => file != null), isTrue);
    expect(peak, lessThanOrEqualTo(2));
  });

  test('refreshes proxy and retries cover download after transport failure', () async {
    final root = await Directory.systemTemp.createTemp('vela-cover-proxy-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    var resolves = 0;
    final created = <_CoverTrackingClient>[];
    final provider = ProxyAwareHttpClientProvider(
      resolve: () async {
        resolves++;
        return resolves == 1
            ? _systemProxy('127.0.0.1', 7890)
            : ResolvedProxy.direct;
      },
      createClient: (proxy) {
        final first = created.isEmpty;
        final client = _CoverTrackingClient((request) async {
          if (first) throw const SocketException('proxy down');
          return http.StreamedResponse(
            Stream<List<int>>.value(_png),
            200,
            contentLength: _png.length,
            headers: const {'content-type': 'image/png'},
          );
        });
        created.add(client);
        return client;
      },
      isWindows: () => true,
    );
    final cache = StreamCoverCache(dataDir: data, proxyProvider: provider,
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')]);
    addTearDown(cache.close);

    final file = await cache.resolve(
      'https://lain.bgm.tv/pic/cover/c/ab/cd/456.jpg',
    );

    expect(file, isNotNull);
    expect(resolves, 2);
    expect(created, hasLength(2));
    expect(created.first.sends, 1);
    expect(created.first.closed, isTrue);
    expect(created.last.sends, 1);
  });

  testWidgets('cached cover renders with cacheWidth and gapless playback', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('vela-cover-widget-');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    const url = 'https://lain.bgm.tv/pic/cover/l/ab/cd/9.jpg';
    final directory = Directory(data.child('stream_covers'));
    directory.createSync(recursive: true);
    File(
      '${directory.path}${Platform.pathSeparator}'
      '${deriveThumbnailCacheKey(url)}.jpg',
    ).writeAsBytesSync(_png, flush: true);
    final previous = StreamCoverCache.instance;
    StreamCoverCache.instance = StreamCoverCache(dataDir: data);
    await tester.runAsync(() => StreamCoverCache.instance.resolve(url));
    addTearDown(() {
      StreamCoverCache.instance = previous;
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 120,
            height: 160,
            child: StreamCoverImage(
              url: url,
              cacheWidth: 360,
              placeholder: const Text('placeholder'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('placeholder'), findsNothing);
    final image = tester.widget<Image>(find.byType(Image));
    expect(image.gaplessPlayback, isTrue);
    expect(image.image, isA<ResizeImage>());
    expect((image.image as ResizeImage).width, 360);
  });
}
