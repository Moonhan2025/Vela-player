import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_range_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

const _policy = StreamAddressPolicy.isolatedLoopbackForTesting(
  allowInsecureHttp: true,
);
const _adapter = StreamRuleAdapter();
const _hits = '<root><a href="one">  A   B </a></root>';
const _media =
    '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nseg.ts\n#EXT-X-ENDLIST\n';
String _master(String path) =>
    '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=999\n$path\n';
const _mp4 = [
  0,
  0,
  0,
  20,
  102,
  116,
  121,
  112,
  105,
  115,
  111,
  109,
  0,
  0,
  0,
  1,
  105,
  115,
  111,
  109,
  0,
  0,
  0,
  8,
  102,
  114,
  101,
  101,
];
StreamRuleTransportResponse _page(String body) => StreamRuleTransportResponse(
  statusCode: 200,
  bodyText: body,
  finalUri: Uri.parse('https://fixture.test/new/index'),
);
CompiledStreamRule _rule([Map<String, Object?> changes = const {}]) {
  final result = streamRuleCompiler.compile(
    StreamRuleDocument(
      id: 'demo',
      version: '1',
      name: 'demo',
      enabled: true,
      baseUrl: changes['baseUrl'] as String? ?? 'https://fixture.test',
      payload: {
        'baseUrl': 'https://fixture.test',
        'searchURL': '/search?q=@keyword',
        'searchList': '//a',
        'searchName': '.',
        'searchResult': '@href',
        'chapterRoads': '//div',
        'chapterResult': './/a',
        ...changes,
      },
    ),
  );
  expect(
    result.compatible,
    isTrue,
    reason: result.diagnostics.map((e) => e.code).join(','),
  );
  return result.compiled!;
}

Future<Uri> _serve(void Function(HttpRequest) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((r) async {
    await r.drain<void>();
    handler(r);
    await r.response.close();
  });
  return Uri.parse('http://fixture.test:${server.port}/root');
}

StreamTransport _transport({bool public = false}) {
  final transport = StreamTransport(
    allowedHosts: {'fixture.test'},
    addressPolicy: _policy,
    resolveHostForTesting: (_) async => [InternetAddress.loopbackIPv4],
    minimumRequestInterval: Duration.zero,
    hostPolicy: public
        ? StreamTransportHostPolicy.publicHttpsMediaOnly
        : StreamTransportHostPolicy.explicitAllowlist,
  );
  addTearDown(transport.close);
  return transport;
}

Future<StreamMediaLease> _lease(
  Uri uri, {
  Map<String, String> headers = const {},
}) async {
  final lease = await StreamMediaLease.start(
    transport: _transport(public: true),
    sourceUri: uri,
    headers: headers,
    prefetchInitialSegments: false,
  );
  addTearDown(lease.release);
  return lease;
}

Future<(int, List<int>)> _get(Uri uri, [String? range]) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final req = await client.getUrl(uri);
    if (range != null) req.headers.set('range', range);
    final res = await req.close();
    return (res.statusCode, await res.expand((x) => x).toList());
  } finally {
    client.close(force: true);
  }
}

Future<String> _manifest(Uri uri) async => utf8.decode((await _get(uri)).$2);
Uri _entry(Uri uri, String text) => uri.resolve(
  const LineSplitter()
      .convert(text)
      .firstWhere((e) => e.isNotEmpty && !e.startsWith('#')),
);
void main() {
  test('delimiter keyword and duplicate form values preserve encoding', () {
    final request = _adapter.buildSearchRequest(_rule({
      'searchURL':'/find--@keyword--?q=@keyword&tag=a&tag=b',
      'usePost':true,
    }), keyword:'A + B');
    expect(request.uri.path, '/find--A%20%2B%20B--');
    expect(request.uri.hasQuery,isFalse);
    expect(request.bodyText,'q=A+%2B+B&tag=a&tag=b');
  });
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  for (final api in [false, true]) {
    test(
      api
          ? 'B02 nested JSON and merged headers'
          : 'B01 compiled form POST reaches server',
      () async {
        final rule = _rule(
          api
              ? {
                  'searchMode': 'api',
                  'searchApiConfig': {
                    'headers': {'X-One': 'alpha'},
                    'request': {
                      'headers': {'X-Two': 'beta'},
                      'method': 'POST',
                      'url': '/search',
                      'bodyType': 'json',
                      'body': {
                        'filter': {'q': '{{keyword}}'},
                      },
                    },
                    'listPath': 'items',
                    'namePath': '.title',
                    'sourcePath': '.id',
                  },
                }
              : {'usePost': true},
        );
        final request = _adapter.buildSearchRequest(rule, keyword: 'test');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        String? received;
        server.listen((r) async {
          received = [
            r.method,
            await utf8.decoder.bind(r).join(),
            if (api) ...[r.headers.value('x-one'), r.headers.value('x-two')],
          ].join('|');
          await r.response.close();
        });
        final result = await StreamTransportRuleHttpClient(_transport()).send(
          StreamRuleTransportRequest(
            stage: request.stage,
            format: request.format,
            method: request.method,
            uri: request.uri.replace(scheme: 'http', port: server.port),
            headers: request.headers,
            body: request.body,
          ),
          cancellation: StreamRequestCancellation(),
        );
        expect(result.status, StreamFetchStatus.ok);
        expect(
          received,
          api ? 'POST|{"filter":{"q":"test"}}|alpha|beta' : 'POST|q=test',
        );
      },
    );
  }
  test('B02 legacy capability aliases and deprecated rule', () {
    for (final field in ['muliSources', 'multiSources']) {
      expect(_rule({field: true}).multiSources, isTrue);
    }
    final stale = streamRuleCompiler.compile(
      StreamRuleDocument(
        id: 'old',
        version: '1',
        name: 'old',
        enabled: true,
        payload: {..._rule().document.payload, 'deprecated': true},
      ),
    );
    expect(stale.compatible, isFalse);
    expect(stale.diagnostics.map((e) => e.code), contains('deprecated'));
  });
  test('B03 GBK, meta, fallback and UTF8', () {
    for (final charset in ['gbk', 'meta', '', 'utf-8']) {
      final bytes = [
        ...ascii.encode(
          '${charset == 'meta' ? '<meta charset="gb18030"/>' : ''}<a href="/a">',
        ),
        ...charsetBytes(charset),
        ...ascii.encode('</a>'),
      ];
      final response = StreamFetchResponse(
        statusCode: 200,
        headers: {'content-type': 'text/html; charset=$charset'},
        bodyBytes: Uint8List.fromList(bytes),
        uri: Uri.parse('https://fixture.test'),
      );
      expect(
        _adapter.parseSearchResponse(_rule(), _page(response.text)).single.name,
        '中文',
      );
    }
  });
  test('B03 GB18030 four-byte code point', () {
    final response = StreamFetchResponse(
      statusCode: 200,
      headers: const {'Content-Type': 'text/html; charset=GB18030'},
      bodyBytes: Uint8List.fromList([0x90, 0x30, 0x81, 0x30]),
      uri: Uri.parse('https://fixture.test'),
    );
    expect(response.text, String.fromCharCode(0x10000));
  });
  test('B04 scalar and attribute fields', () {
    for (final expression in [
      'normalize-space(string(.))',
      "concat(substring(normalize-space(.),1,1),' B')",
    ]) {
      final item = _adapter
          .parseSearchResponse(
            _rule({'searchName': expression, 'searchResult': 'string(@href)'}),
            _page(_hits),
          )
          .single;
      expect(item.name, 'A B');
      expect(item.url!.path, '/new/one');
    }
  });
  test('B05 sibling and global position', () {
    final page = _page(
      '<root><p><a href="a">a</a><a href="b">b</a></p><p><a href="c">c</a></p></root>',
    );
    for (final e in {
      '//a[1]': 'ac',
      '//a[last()]': 'bc',
      '(//a)[1]': 'a',
    }.entries) {
      expect(
        _adapter
            .parseSearchResponse(_rule({'searchList': e.key}), page)
            .map((i) => i.name)
            .join(),
        e.value,
      );
    }
  });
  test('B06 bad episode isolation, attribute title and lazy link', () {
    final page = _page(
      '<div><a href="one">A</a><a href="javascript:void(0)">bad</a><a title="B" href="two"/><a data-src="three">C</a></div>',
    );
    expect(
      _adapter
          .directMediaUri(_page('<video src="" data-src="lazy.mp4"></video>'))!
          .path,
      '/new/lazy.mp4',
    );
    final warnings = <StreamRuleDiagnostic>[];
    final items = StreamRuleAdapter(onDiagnostic: warnings.add)
        .parseChapterResponse(_rule({'chapterResult': './/a/@href'}), page);
    expect(warnings.single.severity, StreamRuleDiagnosticSeverity.warning);
    expect(items.map((e) => e.name), ['A', 'B']);
    expect(items.last.url!.path, '/new/two');
    expect(
      _adapter.parseChapterResponse(_rule(), page).last.url!.path,
      '/new/three',
    );
  });
  test('B07 stage deadline within hard timeout', () {
    final url = Uri.parse('https://fixture.test/play');
    final play = WebViewSniffRequest(
      sessionId: 'demo',
      url: url,
    ).toChannelArguments();
    final dom = WebViewPageRequest(
      sessionId: 'demo',
      url: url,
    ).toChannelArguments();
    expect(dom['initialTimeoutMs'], isA<int>());
    expect(
      dom['initialTimeoutMs'] as int,
      lessThan(play['initialTimeoutMs'] as int),
    );
    expect(play['initialTimeoutMs'] as int, lessThan(play['timeoutMs'] as int));
  });
  test('B08 reject fragments, redirects and ads, consume backup', () async {
    const channel = MethodChannel('fixture');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'status': 'found',
        'mediaUrl': 'https://fixture.test/ad/clip.mp4',
        'mediaKind': 'mp4',
        'candidates': [
          for (final path in [
            'seg.ts',
            'key.key',
            'manifest.mpd',
            'redirect.mp4',
            'main.m3u8',
            'backup.mp4',
          ])
            {
              'mediaUrl': 'https://fixture.test/$path',
              'mediaKind': 'mp4',
              'httpStatus': path == 'redirect.mp4' ? 302 : 200,
            },
        ],
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final sniffer = MethodChannelWebViewSniffer(channel: channel);
    addTearDown(sniffer.dispose);
    final result = await sniffer.sniff(
      WebViewSniffRequest(
        sessionId: 'fixture',
        url: Uri.parse('https://fixture.test/play'),
      ),
    );
    expect(result.mediaUri?.path, '/main.m3u8');
    expect(result.alternatives.single.mediaUri?.path, '/backup.mp4');
    final retry = await sniffer.sniff(
      WebViewSniffRequest(
        sessionId: 'retry',
        url: Uri.parse('https://fixture.test/play'),
        excludedUrls: {result.mediaUrl!},
      ),
    );
    expect(retry.mediaUri?.path, '/backup.mp4');
  });
  test('B09 extensionless MIME and HLS validation', () async {
    expect(
      classifyWebViewMediaUrl(
        'https://fixture.test/blob',
        contentType: 'video/mp4',
      ),
      StreamMediaKind.mp4,
    );
    expect(
      classifyWebViewMediaUrl(
        'https://fixture.test/blob',
        contentType: 'application/x-mpegurl',
      ),
      StreamMediaKind.hls,
    );
    final uri = await _serve((r) => r.response.write(_media));
    expect(
      await _manifest((await _lease(uri)).manifestUri),
      contains('#EXTINF'),
    );
  });
  test('B10 signed runtime media via resolver, redacted lease and manifest', () async {
    const secret = 'uniqueFixture';
    final uri = await _serve((r) {
      switch (r.uri.path) {
        case '/search':
          r.response.write(_hits);
        case '/one':
          r.response.write('<div><a href="/play">A</a></div>');
        case '/play':
          r.response.write('<video src="/a.m3u8?token=$secret"/>');
        default:
          r.response.write(
            r.uri.queryParameters['token'] == secret ? _media : 'bad',
          );
      }
    });
    final rule = _rule({'baseUrl': uri.origin});
    final result = await StreamRuleResolver.forTransport(_transport()).resolve(
      rule: rule,
      keyword: 'A',
      workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
      chapterSelection: const StreamRuleChapterSelection(
        roadIndex: 0,
        episodeIndex: 0,
      ),
    );
    expect(result.status, StreamRuleResolutionStatus.ok);
    final grant = result.lease!.consume().grant!;
    final lease = await _lease(grant.mediaUri);
    expect(
      '$grant $result ${rule.document.toJson()} ${await _manifest(lease.manifestUri)}',
      isNot(contains(secret)),
    );
    for (final key in ['sig', 'token', 'auth', 'signature', 'expires']) {
      final url = 'https://fixture.test/video.mp4?$key=$secret';
      expect(_adapter.directMediaUri(_page(url)).toString(), url);
      expect(
        () => StreamRuleUrlGuard.resolveUrl(url),
        throwsA(isA<StreamRuleFormatException>()),
      );
    }
  });
  test('B11 two redirects and exact limit', () async {
    final uri = await _serve((r) {
      final n = int.parse(r.uri.path.substring(1));
      if (n == 0) {
        r.response.write(_media);
        return;
      }
      r.response.statusCode = 302;
      r.response.headers.set('location', '/${n - 1}');
    });
    final transport = _transport();
    expect((await transport.get(uri.resolve('/2'))).ok, isTrue);
    expect(
      (await transport.get(uri.resolve('/3'))).status,
      StreamFetchStatus.tooManyRedirects,
    );
  });
  test('B12 cookie bounded to initial origin incl playlist, key and segment', () async {
    final seen = <String, String?>{};
    final cdn = await _serve((r) {
      seen[r.uri.path] = r.headers.value('cookie');
      if (r.uri.path.endsWith('m3u8')) {
        r.response.write(
          _media.replaceFirst(
            '#EXTINF',
            '#EXT-X-KEY:METHOD=AES-128,URI="key"\n#EXTINF',
          ),
        );
      } else {
        r.response.add(List.filled(16, 7));
      }
    });
    final root = await _serve(
      (r) => r.response.write(
        '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="a",URI="${cdn.origin}/audio.m3u8"\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="s",URI="${cdn.origin}/sub.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=123,AUDIO="a",SUBTITLES="s"\n${cdn.origin}/movie.m3u8\n',
      ),
    );
    final lease = await _lease(
      root,
      headers: {'Cookie': 'sid=fixture', 'Referer': 'https://fixture.test/'},
    );
    final media = _entry(lease.manifestUri, await _manifest(lease.manifestUri));
    final text = await _manifest(media);
    await _get(_entry(media, text));
    await _get(
      media.resolve(RegExp('URI="([^"]+)"').firstMatch(text)!.group(1)!),
    );
    expect(
      seen.keys,
      containsAll([
        '/audio.m3u8',
        '/sub.m3u8',
        '/movie.m3u8',
        '/seg.ts',
        '/key',
      ]),
    );
    expect(seen.values, everyElement(isNull));
  });
  test('B13 nested master and loop', () async {
    final uri = await _serve(
      (r) => r.response.write(switch (r.uri.path) {
        '/root' => _master('mid'),
        '/mid' => _master('end'),
        '/loop' => _master('loop'),
        _ => _media,
      }),
    );
    final lease = await _lease(uri);
    final child = _entry(lease.manifestUri, await _manifest(lease.manifestUri));
    expect(await _manifest(child), contains('#EXTINF'));
    final loader = HlsVodLoader(
      _transport(),
      limits: const HlsPlaylistLimits(maxDepth: 3),
    );
    expect((await loader.load(uri)).playlistUri.path, '/end');
    await expectLater(
      loader.load(uri.resolve('loop')),
      throwsA(
        isA<HlsPlaylistException>().having(
          (e) => e.reason,
          'reason',
          HlsPlaylistError.playlistLoop,
        ),
      ),
    );
  });
  test('B14 bandwidth fallback', () async {
    final uri = await _serve((r) {
      if (r.uri.path == '/high') {
        r.response.statusCode = 404;
        return;
      }
      r.response.write(
        r.uri.path == '/root'
            ? '${_master("high")}#EXT-X-STREAM-INF:BANDWIDTH=123\nlow\n'
            : _media,
      );
    });
    expect(
      (await HlsVodLoader(_transport()).load(uri)).playlistUri.path,
      '/low',
    );
  });
  test('B15 optional subtitles unavailable', () async {
    final uri = await _serve((r) {
      if (r.uri.path == '/sub') {
        r.response.statusCode = 404;
        return;
      }
      r.response.write(
        r.uri.path == '/root'
            ? '#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="s",URI="sub"\n#EXT-X-STREAM-INF:BANDWIDTH=123,SUBTITLES="s"\nmain\n'
            : _media,
      );
    });
    final lease = await _lease(uri);
    expect(await _manifest(lease.manifestUri), isNot(contains('SUBTITLES')));
  });
  test('B16 BYTERANGE on oversized object', () async {
    final uri = await _serve((r) {
      if (r.uri.path == '/root') {
        r.response.write(
          _media.replaceFirst('seg.ts', '#EXT-X-BYTERANGE:4@20\nseg.ts'),
        );
        return;
      }
      if (r.headers.value('range') != 'bytes=20-23') {
        r.response.statusCode = 413;
        return;
      }
      r.response.statusCode = 206;
      r.response.headers.set('content-range', 'bytes 20-23/9000000');
      r.response.add([1, 2, 3, 4]);
    });
    final lease = await _lease(uri);
    final text = await _manifest(lease.manifestUri);
    expect(
      (await _get(
        _entry(lease.manifestUri, text),
        text.contains('BYTERANGE') ? 'bytes=20-23' : null,
      )).$2,
      [1, 2, 3, 4],
    );
  });
  test(
    'B16 init and implicit segment offsets use separate local resources',
    () async {
      final seen = <String?>[];
      final uri = await _serve((r) {
        if (r.uri.path == '/root') {
          r.response.write('''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:2
#EXT-X-MAP:URI="video",BYTERANGE="4@0"
#EXTINF:2,
#EXT-X-BYTERANGE:4@4
video
#EXTINF:2,
#EXT-X-BYTERANGE:4
video
#EXT-X-ENDLIST
''');
          return;
        }
        final range = r.headers.value('range');
        seen.add(range);
        if (range == null) {
          r.response.statusCode = 413;
          return;
        }
        r.response.statusCode = 206;
        r.response.headers.set(
          'content-range',
          'bytes ${range.substring(6)}/9000000',
        );
        r.response.add(List.filled(4, seen.length));
      });
      final lease = await _lease(uri);
      final text = await _manifest(lease.manifestUri);
      expect(text, isNot(contains('BYTERANGE')));
      final paths = [
        RegExp('URI="([^"]+)"').firstMatch(text)!.group(1)!,
        ...const LineSplitter()
            .convert(text)
            .where((e) => e.startsWith('http')),
      ];
      expect(paths.toSet(), hasLength(3));
      for (final (i, path) in paths.indexed) {
        expect((await _get(Uri.parse(path))).$2, List.filled(4, i + 1));
      }
      expect(seen, ['bytes=0-3', 'bytes=4-7', 'bytes=8-11']);
    },
  );
  test('B17 address and header restrictions', () async {
    final transport = _transport();
    expect(
      (await transport.get(
        Uri.parse('http://fixture.test/'),
        headers: {'Range': 'bytes=0-1'},
      )).status,
      StreamFetchStatus.blockedHeader,
    );
    expect(
      StreamAddressPolicy.isPublicAddress(InternetAddress('10.0.0.4')),
      isFalse,
    );
  });
  test('B17 reject TLS handshake with a plaintext loopback peer', () async {
    final peer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(peer.close);
    peer.listen((socket) {
      socket.listen((_) {
        socket.write('HTTP/1.1 200 OK\r\n\r\n');
        socket.flush().whenComplete(socket.destroy);
      }, onError: (_) => socket.destroy());
    });
    final url = Uri.parse('https://fixture.test:${peer.port}/stream');
    expect((await _transport().get(url)).status, StreamFetchStatus.tlsError);
  });
  test('B18 sequential 200 and 206 without length', () async {
    final uri = await _serve((r) {
      if (r.uri.path == '/movie' &&
          r.uri.queryParameters['auth'] != 'uniqueFixture') {
        r.response.statusCode = 403;
        return;
      }
      if (r.uri.path == '/gone') {
        r.response.statusCode = 404;
        return;
      }
      r.response.headers.set('content-type', 'video/mp4');
      if (r.uri.path == '/prefix') {
        final bytes = [0, 0, 0, 8, 102, 114, 101, 101, ..._mp4];
        r.response.contentLength = bytes.length;
        r.response.add(bytes);
        return;
      }
      if (r.uri.path == '/partial') {
        r.response.statusCode = 206;
        r.response.headers.set('content-range', 'bytes 0-15/${_mp4.length}');
        r.response.add(_mp4.take(16).toList());
        return;
      }
      r.response.contentLength = _mp4.length;
      r.response.add(_mp4);
    });
    final manager = StreamRangeLeaseManager(
      transport: _transport(),
      addressPolicy: _policy,
    );
    addTearDown(manager.close);
    final lease = await manager.open(
      sourceUri: uri.resolve('/movie?auth=uniqueFixture'),
    );
    expect(lease.uri.hasQuery, isFalse);
    expect(lease.seekable, isFalse);
    expect((await _get(lease.uri)).$2, _mp4);
    expect((await _get(lease.uri, 'bytes=5-')).$1, 416);
    expect(
      (await manager.open(sourceUri: uri.resolve('prefix'))).seekable,
      isFalse,
    );
    expect(
      (await manager.open(sourceUri: uri.resolve('partial'))).seekable,
      isTrue,
    );
    await expectLater(
      manager.open(sourceUri: uri.resolve('gone')),
      throwsA(
        isA<StreamRangeLeaseException>().having(
          (e) => e.reason,
          'not 403',
          isNot(StreamRangeLeaseError.upstreamRejected),
        ),
      ),
    );
  });
}

List<int> charsetBytes(String charset) =>
    charset == 'utf-8' ? utf8.encode('中文') : [0xd6, 0xd0, 0xce, 0xc4];
