import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';

final class _RawResponse {
  _RawResponse({required this.status, required this.bytes, required this.headers});

  final int status;
  final List<int> bytes;
  final Map<String, String> headers;

  String get text => utf8.decode(bytes);

  String? header(String name) {
    final lower = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }
}

final class _OriginMappingTransport implements StreamRuleTransport {
  _OriginMappingTransport({
    required this.syntheticOrigin,
    required this.loopbackOrigin,
  });

  final Uri syntheticOrigin;
  final Uri loopbackOrigin;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);
  final List<Uri> mappedRequests = <Uri>[];
  final List<Uri> blockedRequests = <Uri>[];

  bool _sameOrigin(Uri a, Uri b) =>
      a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      a.port == b.port;

  Uri map(Uri uri) {
    if (uri.userInfo.isNotEmpty ||
        !_sameOrigin(uri, syntheticOrigin) ||
        uri.path.contains('..') ||
        uri.path.contains('\\')) {
      blockedRequests.add(uri);
      throw StateError('blocked_origin: ${uri.scheme}://${uri.host}:${uri.port}');
    }
    final mapped = uri.replace(
      scheme: loopbackOrigin.scheme,
      host: loopbackOrigin.host,
      port: loopbackOrigin.port,
    );
    mappedRequests.add(mapped);
    return mapped;
  }

  Future<_RawResponse> requestRaw(
    Uri uri, {
    String method = 'GET',
    Map<String, String> headers = const <String, String>{},
    String? bodyText,
  }) async {
    final mapped = map(uri);
    final request = await _client.openUrl(method, mapped);
    headers.forEach(request.headers.set);
    if (bodyText != null) {
      final bytes = utf8.encode(bodyText);
      request.headers.contentLength = bytes.length;
      request.add(bytes);
    }
    final response = await request.close();
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
    }
    final responseHeaders = <String, String>{};
    response.headers.forEach((name, values) {
      responseHeaders[name] = values.join(',');
    });
    return _RawResponse(
      status: response.statusCode,
      bytes: bytes,
      headers: responseHeaders,
    );
  }

  @override
  Future<StreamRuleTransportResponse> send(
    StreamRuleTransportRequest request,
  ) async {
    final mapped = map(request.uri);
    final httpRequest = await _client.openUrl(request.method, mapped);
    request.headers.forEach(httpRequest.headers.set);
    final body = request.bodyText;
    if (body != null) {
      final bytes = utf8.encode(body);
      httpRequest.headers.contentLength = bytes.length;
      httpRequest.add(bytes);
    }
    final response = await httpRequest.close();
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
    }
    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      headers[name] = values.join(',');
    });
    return StreamRuleTransportResponse(
      statusCode: response.statusCode,
      bodyText: utf8.decode(bytes),
      headers: headers,
      finalUri: request.uri,
    );
  }

  void close() => _client.close(force: true);
}

Directory _fixtureDirectory() {
  var directory = Directory.current.absolute;
  for (var i = 0; i < 8; i++) {
    final candidate = Directory('${directory.path}/test/fixtures/stream');
    if (File('${candidate.path}/truth.json').existsSync() &&
        File('${candidate.path}/kazumi_import.json').existsSync()) {
      return candidate;
    }
    final nested = Directory(
      '${directory.path}/apps/vela_desktop/test/fixtures/stream',
    );
    if (File('${nested.path}/truth.json').existsSync() &&
        File('${nested.path}/kazumi_import.json').existsSync()) {
      return nested;
    }
    if (directory.parent.path == directory.path) break;
    directory = directory.parent;
  }
  throw StateError('tracked_stream_fixture_not_found');
}

List<Map<String, Object?>> _mapList(Object? value) => (value as List)
    .map((item) => Map<String, Object?>.from(item as Map))
    .toList();

List<int> _payload(String tag, int length) {
  final source = utf8.encode(tag);
  return List<int>.generate(
    length,
    (index) => (source[index % source.length] + index) & 0xff,
    growable: false,
  );
}

List<int> _mp4Bytes(Map<String, Object?> episode) => _payload(
      episode['payloadTag'] as String,
      episode['payloadLength'] as int,
    );

List<int> _hlsSegmentBytes(
  Map<String, Object?> truth,
  String episodeId,
  int index,
) {
  final hls = truth['hls'] as Map;
  return _payload('TS-$episodeId-$index', hls['segmentLength'] as int);
}

String _hlsPlaylistText(Map<String, Object?> truth, String episodeId) {
  final hls = truth['hls'] as Map;
  final count = hls['segmentsPerPlaylist'] as int;
  final target = hls['targetDuration'] as int;
  final buffer = StringBuffer('#EXTM3U\n#EXT-X-VERSION:3\n');
  buffer.writeln('#EXT-X-TARGETDURATION:$target');
  buffer.writeln('#EXT-X-MEDIA-SEQUENCE:0');
  for (var i = 0; i < count; i++) {
    buffer.writeln('#EXTINF:$target,');
    buffer.writeln('seg${i.toString().padLeft(3, '0')}.ts');
  }
  buffer.writeln('#EXT-X-ENDLIST');
  return buffer.toString();
}

List<Map<String, Object?>> _allEpisodes(Map<String, Object?> truth) {
  final result = <Map<String, Object?>>[];
  for (final season in _mapList(truth['seasons'])) {
    result.addAll(_mapList(season['episodes']));
  }
  return result;
}

final class _FixtureServer {
  _FixtureServer(this.truth) {
    _episodes = _allEpisodes(truth);
    _episodesById = <String, Map<String, Object?>>{
      for (final episode in _episodes) episode['id'] as String: episode,
    };
    _titles = Map<String, String>.from(
      (truth['titles'] as Map).map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      ),
    );
    _hlsByEpisode = Map<String, String>.from(
      ((truth['hls'] as Map)['byEpisode'] as Map).map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      ),
    );
    _word = truth['word'] as String;
  }

  final Map<String, Object?> truth;
  late final List<Map<String, Object?>> _episodes;
  late final Map<String, Map<String, Object?>> _episodesById;
  late final Map<String, String> _titles;
  late final Map<String, String> _hlsByEpisode;
  late final String _word;
  late HttpServer _server;
  int _aliasCounter = 0;

  int get port => _server.port;
  Uri get origin => Uri(scheme: 'http', host: '127.0.0.1', port: port);

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) {
      unawaited(_handle(request));
    });
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _json(HttpRequest request, int status, Object? data) async {
    final body = utf8.encode(jsonEncode(data));
    request.response.statusCode = status;
    request.response.headers.contentType =
        ContentType.parse('application/json; charset=utf-8');
    request.response.headers.contentLength = body.length;
    if (request.method != 'HEAD') request.response.add(body);
    await request.response.close();
  }

  Future<void> _text(
    HttpRequest request,
    int status,
    String body,
    String type,
  ) async {
    final bytes = utf8.encode(body);
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.parse(type);
    request.response.headers.contentLength = bytes.length;
    if (request.method != 'HEAD') request.response.add(bytes);
    await request.response.close();
  }

  Future<void> _sendBytes(
    HttpRequest request,
    List<int> bytes,
    String type,
  ) async {
    final rangeHeader = request.headers.value('range');
    request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    request.response.headers.contentType = ContentType.parse(type);
    if (rangeHeader == null) {
      request.response.statusCode = 200;
      request.response.headers.contentLength = bytes.length;
      if (request.method != 'HEAD') request.response.add(bytes);
      await request.response.close();
      return;
    }
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(rangeHeader.trim());
    int? start;
    int? end;
    if (match != null && (match.group(1)!.isNotEmpty || match.group(2)!.isNotEmpty)) {
      if (match.group(1)!.isEmpty) {
        final suffix = int.tryParse(match.group(2)!);
        if (suffix != null && suffix > 0) {
          start = bytes.length - suffix < 0 ? 0 : bytes.length - suffix;
          end = bytes.length - 1;
        }
      } else {
        start = int.tryParse(match.group(1)!);
        final requestedEnd = match.group(2)!.isEmpty
            ? null
            : int.tryParse(match.group(2)!);
        if (start != null && start < bytes.length) {
          end = requestedEnd == null
              ? bytes.length - 1
              : (requestedEnd >= bytes.length ? bytes.length - 1 : requestedEnd);
        }
      }
    }
    if (start == null || end == null || start > end || end >= bytes.length) {
      request.response.statusCode = 416;
      request.response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes */${bytes.length}');
      request.response.headers.contentLength = 0;
      await request.response.close();
      return;
    }
    final slice = bytes.sublist(start, end + 1);
    request.response.statusCode = 206;
    request.response.headers
        .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${bytes.length}');
    request.response.headers.contentLength = slice.length;
    if (request.method != 'HEAD') request.response.add(slice);
    await request.response.close();
  }

  String? _mediaSrc(String token) {
    if (token == 'mm-1') return '/media/s1e1.mp4';
    if (token == 'mm-2') return '/media/s1e3.mp4';
    if (token == 'mm-3') return '/media/s2e2.mp4';
    if (token == 'ep1') return '/media/s1e1.mp4';
    if (token == 'ep2') return '/media/s1e2.mp4';
    if (token == 'ep3') return '/media/s1e3.mp4';
    if (token.startsWith('mp4-')) {
      return _episodesById[token.substring(4)]?['mediaPath'] as String?;
    }
    if (token.startsWith('hls-')) {
      return _hlsByEpisode[token.substring(4)];
    }
    return null;
  }

  Map<String, Object?>? _delimitedDetail(String source) {
    if (source == '199') {
      return <String, Object?>{
        'data': <String, Object?>{
          'vod_play_from': '错配线',
          'vod_play_url': '第1集\$mm-1#第2集\$mm-2#第3集\$mm-3',
        },
      };
    }
    final season = source == '101' ? 1 : source == '201' ? 2 : null;
    if (season == null) return null;
    final episodes = _mapList(
      (_mapList(truth['seasons']).firstWhere((item) => item['number'] == season))
          ['episodes'],
    );
    final mp4Road = [
      for (var i = 0; i < episodes.length; i++)
        '第${i + 1}集\$mp4-${episodes[i]['id']}',
    ].join('#');
    final hlsRoad = [
      for (var i = 0; i < episodes.length; i++)
        '第${i + 1}集\$${i == 0 ? 'hls' : 'mp4'}-${episodes[i]['id']}',
    ].join('#');
    return <String, Object?>{
      'data': <String, Object?>{
        'vod_play_from': '直连MP4线\$\$\$HLS备用线',
        'vod_play_url': '$mp4Road\$\$\$$hlsRoad',
      },
    };
  }

  Map<String, Object?>? _nestedDetail(String source) {
    final season = source == '101' ? 1 : source == '201' ? 2 : null;
    if (season == null) return null;
    final episodes = _mapList(
      (_mapList(truth['seasons']).firstWhere((item) => item['number'] == season))
          ['episodes'],
    );
    Map<String, Object?> road(String name, bool preferHls) => <String, Object?>{
          'name': name,
          'eps': [
            for (var i = 0; i < episodes.length; i++)
              <String, Object?>{
                'num': '第${i + 1}集',
                'key': '${preferHls && i == 0 ? 'hls' : 'mp4'}-${episodes[i]['id']}',
              },
          ],
        };
    return <String, Object?>{
      'roads': <Object?>[road('HLS主线', true), road('MP4备用线', false)],
    };
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final path = request.uri.path;
      final method = request.method;
      if (path.startsWith('/media/')) {
        final key = path.substring('/media/'.length);
        final hlsMatch = RegExp(r'^hls/([^/]+)/media\.m3u8$').firstMatch(key);
        if (hlsMatch != null) {
          final episodeId = hlsMatch.group(1)!;
          if (!_episodesById.containsKey(episodeId)) {
            return await _json(request, 404, <String, Object?>{'error': 'not_found'});
          }
          return await _text(
            request,
            200,
            _hlsPlaylistText(truth, episodeId),
            'application/vnd.apple.mpegurl',
          );
        }
        final segmentMatch = RegExp(r'^hls/([^/]+)/seg(\d{3})\.ts$').firstMatch(key);
        if (segmentMatch != null) {
          final episodeId = segmentMatch.group(1)!;
          final index = int.parse(segmentMatch.group(2)!);
          final hls = truth['hls'] as Map;
          if (!_episodesById.containsKey(episodeId) ||
              index >= (hls['segmentsPerPlaylist'] as int)) {
            return await _json(request, 404, <String, Object?>{'error': 'not_found'});
          }
          return await _sendBytes(
            request,
            _hlsSegmentBytes(truth, episodeId, index),
            'video/mp2t',
          );
        }
        final episode = _episodes.where((item) => item['file'] == key).firstOrNull;
        if (episode == null) {
          return await _json(request, 404, <String, Object?>{'error': 'not_found'});
        }
        return await _sendBytes(request, _mp4Bytes(episode), 'video/mp4');
      }

      final ruleMatch = RegExp(r'^/k([1-5])/(.+)$').firstMatch(path);
      if (ruleMatch == null) {
        return await _json(request, 404, <String, Object?>{'error': 'not_found'});
      }
      final ruleIndex = int.parse(ruleMatch.group(1)!);
      final rest = ruleMatch.group(2)!;
      if (rest == 'find') {
        if (ruleIndex == 5) {
          if (method != 'POST') return await _json(request, 405, <String, Object?>{'error': 'method'});
          String raw;
          try {
            raw = await utf8.decoder.bind(request).join();
          } catch (_) {
            return await _json(request, 400, <String, Object?>{'error': 'invalid_body'});
          }
          Object? body;
          try {
            body = jsonDecode(raw);
          } catch (_) {
            return await _json(request, 400, <String, Object?>{'error': 'invalid_body'});
          }
          final keyword = body is Map ? body['keyword'] : null;
          return await _json(request, 200, <String, Object?>{
            'list': keyword == _word ? _targetRows : <Object?>[],
          });
        }
        if (method != 'GET') return await _json(request, 405, <String, Object?>{'error': 'method'});
        if (ruleIndex == 1 || ruleIndex == 2) {
          return await _text(
            request,
            200,
            '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<results>\n'
                '<article><a href="detail/901">其他作品 S1</a></article>\n'
                '<article><a href="detail/902">其他作品 S2</a></article>\n'
                '</results>\n',
            'application/xml; charset=utf-8',
          );
        }
        if (ruleIndex == 3) {
          return await _json(request, 200, <String, Object?>{
            'list': _unrelatedRows,
          });
        }
        final keyword = request.uri.queryParameters['q'] ?? '';
        return await _json(request, 200, <String, Object?>{
          'list': keyword == _word ? _targetRows : <Object?>[],
        });
      }

      final detailMatch = RegExp(r'^detail/([^/]+)$').firstMatch(rest);
      if (detailMatch != null) {
        final source = Uri.decodeComponent(detailMatch.group(1)!);
        if (ruleIndex <= 3) {
          final encoded = Uri.encodeComponent(source);
          final links = [1, 2, 3]
              .map((n) =>
                  '<a href="../../k$ruleIndex/play/$encoded/1/ep$n">第$n集</a>')
              .join();
          return await _text(
            request,
            200,
            '<!doctype html><html><body><section>$links</section></body></html>',
            'text/html; charset=utf-8',
          );
        }
        if (ruleIndex == 4) {
          final payload = _delimitedDetail(source);
          return await (payload == null
              ? _json(request, 404, <String, Object?>{'error': 'not_found'})
              : _json(request, 200, payload));
        }
        final payload = _nestedDetail(source);
        return await (payload == null
            ? _json(request, 404, <String, Object?>{'error': 'not_found'})
            : _json(request, 200, payload));
      }

      final playMatch = RegExp(r'^play/([^/]+)/([^/]+)/([^/]+)$').firstMatch(rest);
      if (playMatch != null) {
        final source = Uri.decodeComponent(playMatch.group(1)!);
        final token = Uri.decodeComponent(playMatch.group(3)!);
        String? videoSrc;
        if (ruleIndex == 4 && source == 'alias' && token == 'same-url') {
          _aliasCounter++;
          final episodeId = _aliasCounter % 2 == 1 ? 's1e1' : 's2e3';
          videoSrc = _episodesById[episodeId]!['mediaPath'] as String;
        } else {
          videoSrc = _mediaSrc(token);
        }
        if (videoSrc == null) {
          return await _json(request, 404, <String, Object?>{'error': 'unknown_episode'});
        }
        return await _text(
          request,
          200,
          '<!doctype html><html><body><video src="$videoSrc" controls></video></body></html>',
          'text/html; charset=utf-8',
        );
      }
      return await _json(request, 404, <String, Object?>{'error': 'not_found'});
    } catch (_) {
      if (!request.response.headers.chunkedTransferEncoding) {
        try {
          request.response.statusCode = 500;
          await request.response.close();
        } catch (_) {}
      }
    }
  }

  List<Map<String, Object?>> get _unrelatedRows => <Map<String, Object?>>[
        <String, Object?>{'id': '901', 'name': '其他作品 S1'},
        <String, Object?>{'id': '902', 'name': '其他作品 S2'},
      ];

  List<Map<String, Object?>> get _targetRows => <Map<String, Object?>>[
        <String, Object?>{'id': '101', 'name': _titles['101']},
        <String, Object?>{'id': '201', 'name': _titles['201']},
      ];
}

late _FixtureServer _server;
late _OriginMappingTransport _transport;
late Uri _syntheticOrigin;
late Uri _loopbackOrigin;
late Map<String, Object?> _truth;
late List<Map<String, Object?>> _rulePayloads;
late String _ruleText;
late List<Map<String, Object?>> _episodes;
late Map<String, Map<String, Object?>> _episodesById;
late Map<String, String> _titles;
late String _word;

String? _episodeIdForUrl(Uri uri) {
  final path = uri.path;
  for (final episode in _episodes) {
    if (episode['mediaPath'] == path) return episode['id'] as String;
  }
  final hls = (_truth['hls'] as Map)['byEpisode'] as Map;
  for (final entry in hls.entries) {
    if (entry.value == path) return entry.key.toString();
  }
  return null;
}

Future<StreamRuleTransportResponse> _fetchStage(
  StreamRuleTransportRequest request,
) async {
  expect(request.uri.scheme, _syntheticOrigin.scheme);
  expect(request.uri.host.toLowerCase(), _syntheticOrigin.host.toLowerCase());
  expect(request.uri.port, _syntheticOrigin.port);
  final response = await _transport.send(request);
  expect(
    response.statusCode,
    200,
    reason:
        'uri=${request.uri} mapped=${_transport.mappedRequests.last} body=${response.bodyText}',
  );
  return response;
}

String _videoSrcFromHtml(String html) {
  final match = RegExp(r'<video\b[^>]*\bsrc="([^"]+)"', caseSensitive: false)
      .firstMatch(html);
  expect(match, isNotNull, reason: 'play page must contain video src');
  return match!.group(1)!;
}

void main() {
  const adapter = StreamRuleAdapter();
  const importer = StreamRuleImporter();

  setUpAll(() async {
    HttpOverrides.global = null;
    final fixtureDir = _fixtureDirectory();
    _ruleText =
        await File('${fixtureDir.path}/kazumi_import.json').readAsString();
    _truth = Map<String, Object?>.from(
      jsonDecode(await File('${fixtureDir.path}/truth.json').readAsString())
          as Map,
    );
    _rulePayloads = _mapList(jsonDecode(_ruleText));
    _syntheticOrigin = Uri.parse(_truth['syntheticOrigin'] as String);
    _word = _truth['word'] as String;
    _titles = Map<String, String>.from(
      (_truth['titles'] as Map).map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      ),
    );
    _episodes = _allEpisodes(_truth);
    _episodesById = <String, Map<String, Object?>>{
      for (final episode in _episodes) episode['id'] as String: episode,
    };
    _server = _FixtureServer(_truth);
    await _server.start();
    _loopbackOrigin = _server.origin;
    _transport = _OriginMappingTransport(
      syntheticOrigin: _syntheticOrigin,
      loopbackOrigin: _loopbackOrigin,
    );
  });

  tearDownAll(() async {
    _transport.close();
    await _server.close();
  });

  test('production loopback guard stays intact while synthetic HTTPS rules import',
      () {
    expect(_rulePayloads, hasLength(5));
    for (var i = 0; i < 5; i++) {
      final rule = _rulePayloads[i];
      expect(rule['baseURL'], 'https://vela-fixture.invalid/k${i + 1}/');
      expect(rule['useWebview'], isFalse);
      expect(rule['version'], '1');
      expect((rule['baseURL'] as String).contains('127.0.0.1'), isFalse);
    }
    expect(_loopbackOrigin.scheme, 'http');
    expect(_loopbackOrigin.host, '127.0.0.1');
    expect(_loopbackOrigin.hasPort, isTrue);
    expect(_loopbackOrigin.port, greaterThan(0));
    expect(_ruleText.contains('127.0.0.1'), isFalse);
    expect(_ruleText.contains('19081'), isFalse);

    final batch = importer.importJson(_ruleText);
    expect(batch.entries, hasLength(5));
    expect(
      batch.entries.map((entry) => entry.disposition),
      everyElement(StreamRuleImportDisposition.added),
    );
    final persisted = batch.persistedRules;
    expect(persisted, hasLength(5));
    expect(persisted.map((rule) => rule.declaredVersion).toSet(), <String>{'1'});
    expect(persisted.map((rule) => rule.version).toSet(), hasLength(5));
    expect(persisted.map((rule) => rule.id).toSet(), hasLength(5));
    for (final rule in persisted) {
      expect(rule.version, matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(rule.baseUrl, startsWith('https://vela-fixture.invalid/k'));
    }
    for (final entry in batch.entries) {
      expect(entry.preview!.requiresWebview, isFalse);
      expect(entry.preview!.compatible, isTrue);
      expect(entry.compiled, isNotNull);
    }
    expect(batch.entries[3].preview!.playReady, isTrue);
    expect(batch.entries[4].preview!.playReady, isTrue);

    final duplicate = importer.importJson(_ruleText, existing: persisted);
    expect(
      duplicate.entries.map((entry) => entry.disposition),
      everyElement(StreamRuleImportDisposition.duplicate),
    );
    final changed = _rulePayloads
        .map((rule) => Map<String, Object?>.from(rule))
        .toList();
    changed[0]['description'] = 'changed payload while declared version stays 1';
    final conflict = importer.importPayload(changed, existing: persisted);
    expect(conflict.entries.first.disposition,
        StreamRuleImportDisposition.conflict);
    expect(conflict.entries.first.preview!.version, isNot(persisted[0].version));

    final loopbackRule = Map<String, Object?>.from(_rulePayloads[0]);
    loopbackRule['baseURL'] = 'http://127.0.0.1:${_loopbackOrigin.port}/k1/';
    final rejected = importer.importPayload(loopbackRule);
    expect(rejected.entries.single.disposition,
        StreamRuleImportDisposition.invalid);
    expect(rejected.persistedRules, isEmpty);

    expect(
      () => _transport.map(
        Uri.parse('http://127.0.0.1:${_loopbackOrigin.port}/k1/find'),
      ),
      throwsStateError,
    );
    expect(
      () => _transport.map(Uri.parse('https://other.invalid/k1/find')),
      throwsStateError,
    );
    expect(_transport.blockedRequests, hasLength(2));
  });

  test('R1 compiled routes: first three rules miss and fourth hits two seasons',
      () async {
    final batch = importer.importJson(_ruleText);
    final entries = batch.entries;
    final targets = _titles.values.toSet();
    for (var i = 0; i < 3; i++) {
      final compiled = entries[i].compiled!;
      final request = adapter.buildSearchRequest(compiled, keyword: _word);
      final response = await _fetchStage(request);
      final items = adapter.parseSearchResponse(compiled, response);
      expect(items, isNotEmpty, reason: 'rule ${i + 1} has parseable rows');
      expect(items.where((item) => targets.contains(item.name)), isEmpty);

      final chapterRequest = adapter.buildChapterRequest(
        compiled,
        source: items.first.source,
        detailUrl: items.first.url,
      );
      final chapterResponse = await _fetchStage(chapterRequest);
      final rawRoads =
          adapter.parseChapterRoadsResponse(compiled, chapterResponse);
      expect(rawRoads, hasLength(1));
      expect(rawRoads.first.episodes, hasLength(3));
      expect(
        () => adapter.parseChapterRoadsResponse(
          compiled,
          const StreamRuleTransportResponse(
            statusCode: 200,
            bodyText:
                '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "https://vela-fixture.invalid/x">]><section><a href="/x">x</a></section>',
          ),
        ),
        throwsA(
          isA<StreamRuleFormatException>().having(
            (error) => error.code,
            'code',
            'external_entity_rejected',
          ),
        ),
      );

      final normalizedChapter = StreamRuleTransportResponse(
        statusCode: chapterResponse.statusCode,
        bodyText: chapterResponse.bodyText.replaceFirst(
          RegExp(r'<!doctype[^>]*>', caseSensitive: false),
          '',
        ),
        headers: chapterResponse.headers,
        finalUri: chapterResponse.finalUri,
      );
      final roads =
          adapter.parseChapterRoadsResponse(compiled, normalizedChapter);
      expect(roads, hasLength(1));
      expect(roads.first.episodes, hasLength(3));
      for (final episode in roads.first.episodes) {
        expect(episode.url, isNotNull);
        expect(episode.url!.scheme, _syntheticOrigin.scheme);
        expect(episode.url!.host.toLowerCase(),
            _syntheticOrigin.host.toLowerCase());
      }
    }

    final fourth = entries[3].compiled!;
    final searchRequest = adapter.buildSearchRequest(fourth, keyword: _word);
    final searchResponse = await _fetchStage(searchRequest);
    final items = adapter.parseSearchResponse(fourth, searchResponse);
    expect(items.map((item) => item.name).toList(), <String>[
      _titles['101']!,
      _titles['201']!,
    ]);
    expect(items.map((item) => item.source).toList(), <String>['101', '201']);
    for (final item in items) {
      final chapterRequest =
          adapter.buildChapterRequest(fourth, source: item.source);
      final chapterResponse = await _fetchStage(chapterRequest);
      final roads =
          adapter.parseChapterRoadsResponse(fourth, chapterResponse);
      expect(roads, hasLength(2));
      expect(roads.map((road) => road.name).toList(),
          <String>['直连MP4线', 'HLS备用线']);
      for (final road in roads) {
        expect(road.episodes, hasLength(3));
        expect(road.episodes.map((episode) => episode.name).toList(),
            <String>['第1集', '第2集', '第3集']);
      }
    }

    final fifth = entries[4].compiled!;
    final postRequest = adapter.buildSearchRequest(fifth, keyword: _word);
    expect(postRequest.method, 'POST');
    final postResponse = await _fetchStage(postRequest);
    final fifthItems = adapter.parseSearchResponse(fifth, postResponse);
    expect(fifthItems.map((item) => item.name).toList(), <String>[
      _titles['101']!,
      _titles['201']!,
    ]);

    final badPost = await _transport.send(StreamRuleTransportRequest(
      stage: StreamRuleStageKind.search,
      format: StreamRuleRequestFormat.api,
      method: 'POST',
      uri: Uri.parse('$_syntheticOrigin/k5/find'),
      headers: const <String, String>{'Content-Type': 'application/json'},
      body: '{bad',
    ));
    expect(badPost.statusCode, 400);
    final unknownRule = await _transport.requestRaw(
      Uri.parse('$_syntheticOrigin/k9/find'),
    );
    expect(unknownRule.status, 404);
  });

  test('R1 play parsing real error is preserved while play pages, Range and HLS work',
      () async {
    final batch = importer.importJson(_ruleText);
    final fourth = batch.entries[3].compiled!;
    final searchResponse = await _fetchStage(
      adapter.buildSearchRequest(fourth, keyword: _word),
    );
    final items = adapter.parseSearchResponse(fourth, searchResponse);
    final chapterResponse = await _fetchStage(
      adapter.buildChapterRequest(fourth, source: items.first.source!),
    );
    final roads =
        adapter.parseChapterRoadsResponse(fourth, chapterResponse);
    final mp4Chapter = roads[0].episodes.first;
    final hlsChapter = roads[1].episodes.first;

    final mp4Request = adapter.buildEpisodePageRequest(
      fourth,
      source: items.first.source!,
      chapter: mp4Chapter,
    );
    final mp4Page = await _fetchStage(mp4Request);
    final mp4Src = _videoSrcFromHtml(mp4Page.bodyText);
    final mp4Uri = mp4Request.uri.resolve(mp4Src);
    expect(mp4Src, '/media/s1e1.mp4');
    expect(_episodeIdForUrl(mp4Uri), 's1e1');

    final expectedMp4 = _mp4Bytes(_episodesById['s1e1']!);
    final full = await _transport.requestRaw(mp4Uri);
    expect(full.status, 200);
    expect(full.bytes, expectedMp4);
    expect(sha256.convert(full.bytes).toString(), isNotEmpty);
    final ranged = await _transport.requestRaw(
      mp4Uri,
      headers: <String, String>{'Range': 'bytes=0-31'},
    );
    expect(ranged.status, 206);
    expect(ranged.header('content-range'), 'bytes 0-31/${full.bytes.length}');
    expect(ranged.bytes, expectedMp4.sublist(0, 32));
    final unsatisfied = await _transport.requestRaw(
      mp4Uri,
      headers: <String, String>{'Range': 'bytes=99999999-'},
    );
    expect(unsatisfied.status, 416);

    final missingMedia = await _transport.requestRaw(
      Uri.parse('$_syntheticOrigin/media/missing.mp4'),
    );
    expect(missingMedia.status, 404);

    final hlsRequest = adapter.buildEpisodePageRequest(
      fourth,
      source: items.first.source!,
      chapter: hlsChapter,
    );
    final hlsPage = await _fetchStage(hlsRequest);
    final hlsSrc = _videoSrcFromHtml(hlsPage.bodyText);
    final hlsUri = hlsRequest.uri.resolve(hlsSrc);
    expect(hlsSrc, '/media/hls/s1e1/media.m3u8');
    expect(_episodeIdForUrl(hlsUri), 's1e1');
    final playlist = await _transport.requestRaw(hlsUri);
    expect(playlist.status, 200);
    final playlistText = playlist.text;
    expect(playlistText, contains('#EXT-X-ENDLIST'));
    final segmentLines = playlistText
        .split(RegExp(r'\r?\n'))
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .toList();
    expect(segmentLines, hasLength(2));
    for (var i = 0; i < segmentLines.length; i++) {
      final line = segmentLines[i];
      expect(line.startsWith('/'), isFalse);
      expect(RegExp(r'^[a-z]+:', caseSensitive: false).hasMatch(line), isFalse);
      final segmentUri = hlsUri.resolve(line);
      expect(segmentUri.scheme, _syntheticOrigin.scheme);
      expect(segmentUri.host.toLowerCase(), _syntheticOrigin.host.toLowerCase());
      final segment = await _transport.requestRaw(segmentUri);
      expect(segment.status, 200);
      expect(segment.bytes, _hlsSegmentBytes(_truth, 's1e1', i));
    }

    StreamRuleFormatException? r1PlayPageError;
    try {
      adapter.parsePlayResponse(fourth, mp4Page);
    } on StreamRuleFormatException catch (error) {
      r1PlayPageError = error;
    }
    expect(r1PlayPageError, isNotNull,
        reason: 'R1 real play page parsing error must be preserved');
    expect(r1PlayPageError!.code, 'missing_field');
    expect(
      () => adapter.parsePlayResponse(
        fourth,
        StreamRuleTransportResponse(
          statusCode: mp4Page.statusCode,
          bodyText:
              '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "https://vela-fixture.invalid/x">]><html><body></body></html>',
          headers: mp4Page.headers,
          finalUri: mp4Page.finalUri,
        ),
      ),
      throwsA(
        isA<StreamRuleFormatException>().having(
          (error) => error.code,
          'code',
          'external_entity_rejected',
        ),
      ),
    );

    final xmlBody = mp4Page.bodyText.replaceFirst(
      RegExp(r'<!doctype[^>]*>', caseSensitive: false),
      '',
    );
    final xmlOnlyResponse = StreamRuleTransportResponse(
      statusCode: mp4Page.statusCode,
      bodyText: xmlBody,
      headers: mp4Page.headers,
      finalUri: mp4Page.finalUri,
    );
    StreamRuleFormatException? r1PlaySelectorError;
    try {
      adapter.parsePlayResponse(fourth, xmlOnlyResponse);
    } on StreamRuleFormatException catch (error) {
      r1PlaySelectorError = error;
    }
    expect(r1PlaySelectorError, isNotNull,
        reason: 'R1 real missing play selector error must be preserved');
    expect(r1PlaySelectorError!.code, 'missing_field');
    // ignore: avoid_print
    print('R1_PLAY_SELECTOR_REAL_ERROR=${r1PlaySelectorError.code}');
  });

  test('same-version source switch uses content identity not declared version',
      () async {
    final batch = importer.importJson(_ruleText);
    final compiledByName = <String, CompiledStreamRule>{
      for (final entry in batch.entries) entry.rule!.name: entry.compiled!,
    };
    final s4 = batch.persistedRules.firstWhere((rule) => rule.name == 'S4');
    final s5 = batch.persistedRules.firstWhere((rule) => rule.name == 'S5');
    expect(s4.declaredVersion, '1');
    expect(s5.declaredVersion, '1');
    expect(s4.version, isNot(s5.version));

    final results = <String, Map<String, List<String>>>{};
    for (final name in <String>['S4', 'S5']) {
      final compiled = compiledByName[name]!;
      final searchResponse = await _fetchStage(
        adapter.buildSearchRequest(compiled, keyword: _word),
      );
      final items = adapter.parseSearchResponse(compiled, searchResponse);
      final idsBySeason = <String, List<String>>{};
      for (final item in items) {
        final chapterResponse = await _fetchStage(
          adapter.buildChapterRequest(compiled, source: item.source!),
        );
        final roads =
            adapter.parseChapterRoadsResponse(compiled, chapterResponse);
        final episodeIds = <String>[];
        for (final road in roads) {
          for (final chapter in road.episodes) {
            final request = adapter.buildEpisodePageRequest(
              compiled,
              source: item.source!,
              chapter: chapter,
            );
            final response = await _fetchStage(request);
            final src = _videoSrcFromHtml(response.bodyText);
            final resolved = request.uri.resolve(src);
            final episodeId = _episodeIdForUrl(resolved);
            expect(episodeId, isNotNull);
            if (!episodeIds.contains(episodeId)) {
              episodeIds.add(episodeId!);
            }
          }
        }
        idsBySeason[item.name] = episodeIds;
      }
      results[name] = idsBySeason;
    }
    expect(results['S4']!.keys.toSet(), _titles.values.toSet());
    expect(results['S5']!.keys.toSet(), _titles.values.toSet());
    for (final title in _titles.values) {
      expect(results['S4']![title], hasLength(3));
      expect(results['S5']![title], hasLength(3));
      expect(results['S4']![title]!.toSet(), results['S5']![title]!.toSet());
      for (final id in results['S4']![title]!) {
        expect(_episodesById[id], isNotNull);
      }
    }
    expect(
      _episodesById.keys.toSet(),
      results['S4']!.values.expand((ids) => ids).toSet(),
    );
  });

  test('fixture negative cases: chapter mismatch and same URL different episode',
      () async {
    final batch = importer.importJson(_ruleText);
    final fourth = batch.entries[3].compiled!;
    final cases = _truth['cases'] as Map;
    final mismatchTruth = cases['chapterMismatch'] as Map;
    final mismatchResponse = await _fetchStage(
      adapter.buildChapterRequest(fourth, source: mismatchTruth['source'] as String),
    );
    final roads =
        adapter.parseChapterRoadsResponse(fourth, mismatchResponse);
    expect(roads, hasLength(1));
    final expectedEpisodes = _mapList(mismatchTruth['episodes']);
    expect(roads.first.episodes, hasLength(expectedEpisodes.length));
    for (var i = 0; i < expectedEpisodes.length; i++) {
      final chapter = roads.first.episodes[i];
      final request = adapter.buildEpisodePageRequest(
        fourth,
        source: mismatchTruth['source'] as String,
        chapter: chapter,
      );
      final response = await _fetchStage(request);
      final src = _videoSrcFromHtml(response.bodyText);
      final actual = _episodeIdForUrl(request.uri.resolve(src));
      expect(chapter.name, expectedEpisodes[i]['label']);
      expect(actual, expectedEpisodes[i]['actualEpisode']);
      expect(actual != expectedEpisodes[i]['expectedEpisode'],
          expectedEpisodes[i]['mismatch']);
    }

    final sameUrlTruth = cases['sameUrlDifferentEpisode'] as Map;
    final sameUrl = Uri.parse('$_syntheticOrigin${sameUrlTruth['path']}');
    final first = await _transport.requestRaw(sameUrl);
    final second = await _transport.requestRaw(sameUrl);
    expect(first.status, 200);
    expect(second.status, 200);
    final firstUri = sameUrl.resolve(_videoSrcFromHtml(first.text));
    final secondUri = sameUrl.resolve(_videoSrcFromHtml(second.text));
    expect(firstUri.toString(), isNot(secondUri.toString()));
    final episodes = <String?>[
      _episodeIdForUrl(firstUri),
      _episodeIdForUrl(secondUri),
    ];
    expect(episodes, _mapList(<Object?>[
      for (final value in sameUrlTruth['expectedEpisodes'] as List)
        <String, Object?>{'id': value},
    ]).map((item) => item['id']).toList());
    for (final episodeId in episodes) {
      final episode = _episodesById[episodeId]!;
      final response = await _transport.requestRaw(
        Uri.parse('$_syntheticOrigin${episode['mediaPath']}'),
      );
      expect(response.bytes, _mp4Bytes(episode));
    }
  });
}
