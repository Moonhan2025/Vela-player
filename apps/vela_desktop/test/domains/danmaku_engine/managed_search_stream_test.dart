import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_stream_guard.dart';

const _mime = 'application/vnd.vela.search+ndjson';
const _feeds = ['renren', 'dandan', 'bilibili', 'bahamut'];
const _key = 'Fixture';
const _base = 'http://127.0.0.1:9321';
String _opaque(int id) => 'vl1.${_feeds[id - 1]}.123.fixture$id';
Map<String, Object> _hit(int id) => {
  'animeId': 123,
  'bangumiId': _opaque(id),
  'animeTitle': _key,
  'source': _feeds[id - 1],
  'aliases': ['示例'],
};
String _line(
  String kind,
  List<int> ids, [
  Map<String, Object> tags = const {},
]) =>
    '${jsonEncode({'kind': kind, 'success': true, 'animes': ids.map(_hit).toList(), ...tags})}\n';

class _Child implements Process {
  final _done = Completer<int>();
  @override
  int get pid => 42;
  @override
  Future<int> get exitCode => _done.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  late final IOSink stdin = IOSink(
    StreamController<List<int>>()..stream.listen(null, onDone: kill),
  );
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_done.isCompleted) _done.complete(0);
    return true;
  }
}

Future<DanmuApiSidecarClient> _client(
  http.Client wire, {
  String base = _base,
  bool managed = true,
  List<DanmuServer>? peers,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final client = DanmuApiSidecarClient(
    baseEndpoint: base,
    serverEndpoints: peers,
    httpClient: wire,
    startProcess: managed ? () async => _Child() : null,
    probePort: () async => true,
    portOccupied: (_, _) async => false,
    searchRequestTimeout: timeout,
    searchDeadline: timeout,
  );
  addTearDown(client.dispose);
  expect(await client.ensureSidecarAvailable(), isTrue);
  expect(client.isManagedRunning, managed);
  return client;
}

class _Wire extends http.BaseClient {
  _Wire(this.reply, {this.external = false});
  final bool external;
  final Stream<List<int>> Function() reply;
  final requests = <http.BaseRequest>[];
  int status = 200;
  String type = _mime;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/favorite/list')) {
      return http.StreamedResponse(
        Stream.value(utf8.encode('[]')),
        external ? 200 : 503,
      );
    }
    requests.add(request);
    return http.StreamedResponse(
      reply(),
      status,
      headers: {
        'content-type': '$type; charset=utf-8',
        if (status == 429) 'retry-after': '5',
        if (status == 302) 'location': 'https://other.invalid/',
      },
    );
  }
}

void main() {
  for (var slow = 1; slow <= 4; slow++) {
    test('real GET commits three feeds before ${_feeds[slow - 1]}', () async {
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final release = Completer<void>();
      final received = Completer<String?>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await local.close(force: true);
      });
      final fast = [
        for (var i = 1; i <= 4; i++)
          if (i != slow) i,
      ];
      var searches = 0;
      local.listen((request) async {
        final out = request.response;
        if (request.uri.path.endsWith('/favorite/list')) {
          out.statusCode = 503;
        } else if (request.uri.path.contains('/bangumi/')) {
          expect(request.uri.path, '/api/v2/bangumi/${_opaque(fast.first)}');
          out.write(
            jsonEncode({
              'success': true,
              'bangumi': {
                'episodes': [
                  {'episodeId': 55, 'episodeTitle': 'Episode 1'},
                ],
              },
            }),
          );
        } else {
          expect(request.method, 'GET');
          expect(request.uri.path, '/api/v2/search/anime');
          expect(request.uri.queryParameters, {'keyword': _key});
          expect(request.headers.value('X-Vela-Admin-Token'), isNull);
          expect(request.headers.value('authorization'), isNull);
          searches++;
          if (!received.isCompleted) {
            received.complete(request.headers.value('accept'));
          }
          out.headers.contentType = ContentType.parse(_mime);
          out.bufferOutput = false;
          for (final id in fast) {
            out.add(utf8.encode(_line('batch', [id])));
            await out.flush();
          }
          await release.future;
          out.add(
            utf8.encode(
              _line('batch', [slow]) + _line('final', [1, 2, 3, 4, 1]),
            ),
          );
        }
        await out.close();
      });
      final client = await _client(
        IOClient(HttpClient()..findProxy = (_) => 'DIRECT'),
        base: 'http://127.0.0.1:${local.port}',
      );
      final seen = <String>[];
      final ids = <String>[];
      final ready = Completer<void>();
      final result = client.searchAnime(
        _key,
        query: DanmuManualQuery(),
        onPartialResults: (rows) {
          seen.addAll(rows.map((h) => h.source));
          ids.addAll(rows.map((h) => h.bangumiId));
          if (seen.length == 3) ready.complete();
        },
      );
      final accept = await received.future;
      if (accept != _mime) {
        release.complete();
        await result;
      }
      expect(accept, _mime);
      await ready.future.timeout(const Duration(seconds: 2));
      expect(seen, fast.map((i) => _feeds[i - 1]));
      expect(
        (await client.fetchBangumiEpisodes(ids.first)).single.episodeId,
        55,
      );
      expect(release.isCompleted, isFalse);
      release.complete();
      final finalRows = await result;
      expect(finalRows.map((h) => h.source), _feeds);
      expect(finalRows.map((h) => h.bangumiId), [
        for (var i = 1; i <= 4; i++) _opaque(i),
      ]);
      expect(seen, [...fast.map((i) => _feeds[i - 1]), _feeds[slow - 1]]);
      expect(searches, 1);
    });
  }

  test('only the managed primary negotiates across three endpoints', () async {
    final wire = _Wire(
      () => Stream.value(
        utf8.encode(
          jsonEncode({
            'success': true,
            'animes': [_hit(1)],
          }),
        ),
      ),
    )..type = 'application/json';
    final client = await _client(
      wire,
      peers: [
        (url: 'http://127.0.0.1:9322', label: 'other'),
        (url: 'https://remote.invalid', label: 'remote'),
      ],
    );
    final seen = <String>{};
    final hits = await client.searchAnime(
      _key,
      query: DanmuManualQuery(),
      onPartialResults: (rows) => seen.add(rows.single.serverUrl),
    );
    expect(hits, hasLength(3));
    expect(seen, hasLength(3));
    expect(wire.requests, hasLength(3));
    for (final request in wire.requests) {
      expect(
        request.headers['accept'],
        request.url.origin == _base ? _mime : 'application/json',
      );
      expect(request.headers['X-Vela-Admin-Token'], isNull);
      expect(request.headers['Authorization'], isNull);
    }
  });

  test('a managed background lookup retains ordinary JSON', () async {
    final wire = _Wire(
      () => Stream.value(
        utf8.encode(
          jsonEncode({
            'success': true,
            'animes': [
              {'animeId': 123, 'animeTitle': _key},
            ],
          }),
        ),
      ),
    )..type = 'application/json';
    final client = await _client(wire);
    expect((await client.searchAnime(_key)).single.bangumiId, '123');
    expect(wire.requests.single.headers['accept'], 'application/json');
  });
  for (final external in [false, true]) {
    test('ordinary JSON fallback external=$external', () async {
      final wire = _Wire(
        () => Stream.value(
          utf8.encode(
            jsonEncode({
              'success': true,
              'animes': [_hit(1)],
            }),
          ),
        ),
        external: external,
      )..type = 'application/json';
      final client = await _client(wire, managed: !external);
      final emitted = <String>[];
      final hits = await client.searchAnime(
        _key,
        query: DanmuManualQuery(),
        onPartialResults: (rows) => emitted.add(rows.single.source),
      );
      expect(hits.single.source, 'renren');
      expect(emitted, ['renren']);
      expect(
        wire.requests.single.headers['accept'],
        external ? 'application/json' : _mime,
      );
    });
  }

  test(
    'shared request replays only to active manual runs, final wins',
    () async {
      final body = StreamController<List<int>>();
      final wire = _Wire(() => body.stream);
      final client = await _client(wire);
      final cancelled = DanmuManualQuery();
      final first = <String>[], second = <String>[];
      final observer = client.searchAnime(_key, query: DanmuManualQuery());
      final initial = client.searchAnime(
        _key,
        query: cancelled,
        onPartialResults: (rows) => first.addAll(rows.map((e) => e.source)),
      );
      final data = utf8.encode(_line('batch', [1, 1]));
      for (final byte in data) {
        body.add([byte]);
      }
      await Future<void>.delayed(Duration.zero);
      final next = client.searchAnime(
        _key,
        query: DanmuManualQuery(),
        onPartialResults: (rows) {
          second.addAll(rows.map((e) => e.source));
          throw StateError('isolated observer');
        },
      );
      await Future<void>.delayed(Duration.zero);
      final replayed = List.of(second);
      cancelled.cancel();
      expect(await initial, isEmpty);
      body.add(utf8.encode(_line('batch', [1, 2]) + _line('final', [2, 1, 3])));
      await body.close();
      expect((await observer).map((e) => e.source), [
        'dandan',
        'renren',
        'bilibili',
      ]);
      expect((await next).map((e) => e.source), [
        'dandan',
        'renren',
        'bilibili',
      ]);
      expect(first, ['renren']);
      expect(replayed, ['renren']);
      expect(second, ['renren', 'dandan', 'bilibili']);
      expect(wire.requests, hasLength(1));
    },
  );

  for (final mode in ['stop', 'cancel', 'timeout']) {
    test('current observer leaves on $mode', () async {
      final body = StreamController<List<int>>();
      final off = Completer<void>();
      body.onCancel = () => off.complete();
      final client = await _client(
        _Wire(() => body.stream),
        timeout: const Duration(milliseconds: 300),
      );
      final run = DanmuManualQuery();
      final seen = <String>[];
      final result = client.searchAnime(
        _key,
        query: run,
        onPartialResults: (b) => seen.add(b.single.source),
      );
      body.add(utf8.encode(_line('batch', [1])));
      await Future<void>.delayed(Duration.zero);
      if (mode == 'stop') {
        await client.stop();
        body.add(utf8.encode(_line('batch', [2]) + _line('final', [1, 2])));
        await body.close();
      }
      if (mode == 'cancel') run.cancel();
      expect(await result, isEmpty);
      await off.future.timeout(const Duration(seconds: 1));
      expect(seen, ['renren']);
      if (mode == 'timeout') expect(run.timedOut, isTrue);
    });
  }

  for (final mode in ['timeout', 'limit', 'failure']) {
    test('partial final retains healthy rows and reports $mode', () async {
      final wire = _Wire(
        () => Stream.value(
          utf8.encode(
            _line('batch', [1]) +
                _line(
                  'final',
                  [1],
                  {
                    'partial': true,
                    'timedOut': mode == 'timeout',
                    'failedSources': ['dandan'],
                    if (mode == 'timeout') 'timedOutSources': ['dandan'],
                    if (mode == 'limit') 'rateLimitedSources': ['dandan'],
                  },
                ),
          ),
        ),
      );
      final client = await _client(wire);
      final run = DanmuManualQuery();
      expect(
        (await client.searchAnime(_key, query: run)).single.source,
        'renren',
      );
      expect(run.incompleteSearch, isTrue);
      expect(run.timedOut, mode == 'timeout');
      expect(run.rateLimited, mode == 'limit');
      if (mode == 'failure') expect(run.failed, isTrue);
      final again = await client.searchAnime(_key, query: DanmuManualQuery());
      expect(again, isNotEmpty);
      expect(wire.requests, hasLength(2));
    });
  }

  for (final status in [429, 302]) {
    test('managed status $status wins over body', () async {
      final wire = _Wire(() => Stream.value(utf8.encode(_line('batch', [1]))))
        ..status = status;
      final client = await _client(wire);
      final run = DanmuManualQuery();
      final seen = <String>[];
      expect(
        await client.searchAnime(
          _key,
          query: run,
          onPartialResults: (b) => seen.add(b.single.source),
        ),
        isEmpty,
      );
      expect(wire.requests.single.followRedirects, isFalse);
      expect(seen, isEmpty);
      expect(run.rateLimited, status == 429);
    });
  }

  final large = 'x' * (512 * 1024);
  final end = _line('final', [1]);
  final start = _line('batch', [1]);
  for (final (name, content) in [
    ('no final', start),
    ('truncated', start + end.trimRight()),
    ('bad prefix', 'bad\n$end'),
    ('no success', '{"kind":"final","animes":[]}\n'),
    ('duplicate final', end + end),
    ('after final', end + start),
    ('unknown', _line('other', [1]) + end),
    ('oversized batch', _line('batch', [1], {'extra': large}) + end),
  ]) {
    test('reject $name', () async {
      final wire = _Wire(() => Stream.value(utf8.encode(content)));
      final client = await _client(wire);
      final run = DanmuManualQuery();
      expect(await client.searchAnime(_key, query: run), isEmpty);
      expect(run.failed, isTrue);
    });
  }

  test('only batches have a 512 KiB ceiling', () async {
    final wire = _Wire(
      () => Stream.value(
        utf8.encode(start + _line('final', [1], {'extra': large})),
      ),
    );
    final client = await _client(wire);
    expect(
      (await client.searchAnime(_key, query: DanmuManualQuery())).single.source,
      'renren',
    );
  });

  test('decoded total includes already emitted frames', () async {
    final block = utf8.encode(
      _line('batch', [1], {'extra': 'x' * (256 * 1024)}),
    );
    final wire = _Wire(
      () => Stream.fromIterable([
        for (var i = 0; i < DanmuStreamGuard.maxBytes ~/ block.length + 1; i++)
          block,
        utf8.encode(end),
      ]),
    );
    final client = await _client(wire);
    final run = DanmuManualQuery();
    expect(await client.searchAnime(_key, query: run), isEmpty);
    expect(run.failed, isTrue);
  });
}
