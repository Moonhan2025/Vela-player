import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

const String _seriesId = 'bangumi:900201';
final LogicalEpisodeKey _s2e1 =
    LogicalEpisodeKey(_seriesId, 'bangumi:900201:ep:s2e1');
final LogicalEpisodeKey _s2e2 =
    LogicalEpisodeKey(_seriesId, 'bangumi:900201:ep:s2e2');
final LogicalEpisodeKey _s2e3 =
    LogicalEpisodeKey(_seriesId, 'bangumi:900201:ep:s2e3');

const List<TrackInfo> _videoTrack = <TrackInfo>[
  TrackInfo(id: '1', type: TrackType.video, isSelected: true),
];

late List<CompiledStreamRule> _compiledRules;
late String _fixtureWord;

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

/// Self-contained loopback HTTP fixture for the tracked synthetic stream
/// rules/media. It keeps the I-BRIDGE4/V4 route topology while being
/// migratable to DT without a Node side service or product transport patch.
final class _AutoFixtureServer {
  _AutoFixtureServer(this.truth) {
    _episodes = <Map<String, Object?>>[];
    for (final season in _mapList(truth['seasons'])) {
      _episodes.addAll(_mapList(season['episodes']));
    }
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
  bool failRules = false;
  int mediaVersion = 1;
  int _leaseSeq = 0;
  final Map<String, String> _leaseTokens = <String, String>{};
  final List<String> ruleRequests = <String>[];
  final List<String> mediaRequests = <String>[];
  final List<String> directMediaRequests = <String>[];
  final List<String> leaseRequests = <String>[];

  int get port => _server.port;
  Uri get origin => Uri(scheme: 'http', host: '127.0.0.1', port: port);

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) {
      unawaited(_handle(request));
    });
  }

  void reset() {
    failRules = false;
    mediaVersion = 1;
    _leaseTokens.clear();
    ruleRequests.clear();
    mediaRequests.clear();
    directMediaRequests.clear();
    leaseRequests.clear();
  }

  Future<void> close() => _server.close(force: true);

  String registerLease(String mediaPath) {
    final token = 'lease-${++_leaseSeq}';
    _leaseTokens[token] = mediaPath;
    return token;
  }

  void dropLease(String token) {
    _leaseTokens.remove(token);
  }

  Uri leaseUri(String token, String filename) => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: port,
    path: '/__lease__/$token/$filename',
  );

  List<int> currentMediaBytes(String mediaPath) {
    final base = _baseMediaBytes(mediaPath);
    if (base == null) throw StateError('Unknown media path');
    return _versionedBytes(base);
  }

  List<int> _versionedBytes(List<int> base) =>
      mediaVersion == 1 ? base : <int>[...base, mediaVersion];

  String _etagFor(List<int> bytes) => '"${sha256.convert(bytes)}"';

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
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    request.response.headers.set(HttpHeaders.etagHeader, _etagFor(bytes));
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
    if (match != null &&
        (match.group(1)!.isNotEmpty || match.group(2)!.isNotEmpty)) {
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

  List<int>? _baseMediaBytes(String mediaPath) {
    if (mediaPath.startsWith('/media/hls/')) {
      final match = RegExp(r'^/media/hls/([^/]+)/media\.m3u8$')
          .firstMatch(mediaPath);
      if (match != null && _episodesById.containsKey(match.group(1))) {
        return utf8.encode(_hlsPlaylistText(match.group(1)!));
      }
      final segment =
          RegExp(r'^/media/hls/([^/]+)/seg(\d{3})\.ts$').firstMatch(mediaPath);
      if (segment != null) {
        final episodeId = segment.group(1)!;
        final index = int.parse(segment.group(2)!);
        final hls = truth['hls'] as Map;
        if (_episodesById.containsKey(episodeId) &&
            index < (hls['segmentsPerPlaylist'] as int)) {
          return _payload(
            'TS-$episodeId-$index',
            hls['segmentLength'] as int,
          );
        }
      }
      return null;
    }
    final file = mediaPath.startsWith('/media/')
        ? mediaPath.substring('/media/'.length)
        : null;
    if (file == null) return null;
    final episode = _episodes.where((item) => item['file'] == file).firstOrNull;
    if (episode == null) return null;
    return _payload(
      episode['payloadTag'] as String,
      episode['payloadLength'] as int,
    );
  }

  String _hlsPlaylistText(String episodeId) {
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

  Future<void> _serveResource(
    HttpRequest request,
    String mediaPath,
  ) async {
    final base = _baseMediaBytes(mediaPath);
    if (base == null) {
      await _json(request, 404, <String, Object?>{'error': 'not_found'});
      return;
    }
    final type = mediaPath.endsWith('.m3u8')
        ? 'application/vnd.apple.mpegurl'
        : mediaPath.endsWith('.ts')
        ? 'video/mp2t'
        : 'video/mp4';
    await _sendBytes(request, _versionedBytes(base), type);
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

  List<Map<String, Object?>> get _unrelatedRows => <Map<String, Object?>>[
    <String, Object?>{'id': '901', 'name': '其他作品 S1'},
    <String, Object?>{'id': '902', 'name': '其他作品 S2'},
  ];

  List<Map<String, Object?>> get _targetRows => <Map<String, Object?>>[
    <String, Object?>{'id': '101', 'name': _titles['101']},
    <String, Object?>{'id': '201', 'name': _titles['201']},
  ];

  Future<void> _handle(HttpRequest request) async {
    try {
      final path = request.uri.path;
      final method = request.method;
      if (path.startsWith('/__lease__/')) {
        final parts = path.split('/');
        if (parts.length != 4) {
          return await _json(request, 404, <String, Object?>{'error': 'not_found'});
        }
        final token = parts[2];
        final mediaPath = _leaseTokens[token];
        if (mediaPath == null) {
          return await _json(request, 404, <String, Object?>{'error': 'lease_not_found'});
        }
        leaseRequests.add('$method $path');
        return await _serveResource(request, mediaPath);
      }
      if (path.startsWith('/media/')) {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        mediaRequests.add(
          '$method $path${range == null ? '' : ' range=$range'}',
        );
        directMediaRequests.add(path);
        return await _serveResource(request, path);
      }

      final ruleMatch = RegExp(r'^/k([1-5])/(.+)$').firstMatch(path);
      if (ruleMatch == null) {
        return await _json(request, 404, <String, Object?>{'error': 'not_found'});
      }
      if (failRules) {
        ruleRequests.add('failure');
        return await _json(request, 503, {});
      }
      final ruleIndex = int.parse(ruleMatch.group(1)!);
      final rest = ruleMatch.group(2)!;
      ruleRequests.add(
        '$method $path${request.uri.hasQuery ? '?${request.uri.query}' : ''}',
      );
      if (rest == 'find') {
        if (ruleIndex == 5) {
          if (method != 'POST') {
            return await _json(request, 405, <String, Object?>{'error': 'method'});
          }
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
        if (method != 'GET') {
          return await _json(request, 405, <String, Object?>{'error': 'method'});
        }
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
              .map(
                (n) => '<a href="../../k$ruleIndex/play/$encoded/1/ep$n">第$n集</a>',
              )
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
          videoSrc = '/media/s1e1.mp4';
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
      try {
        if (!request.response.headers.chunkedTransferEncoding) {
          request.response.statusCode = 500;
          await request.response.close();
        }
      } catch (_) {}
    }
  }
}

/// Maps the tracked synthetic HTTPS origin onto the local loopback HTTP
/// fixture while preserving real HTTP requests on the wire.
final class _LocalRuleHttpClient implements StreamRuleHttpClient {
  _LocalRuleHttpClient(this.fixture);

  final _AutoFixtureServer fixture;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    if (cancellation.isCancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    final uri = request.uri;
    if (uri.scheme != 'https' ||
        uri.host.toLowerCase() != 'vela-fixture.invalid' ||
        uri.port != 443) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.hostNotAllowed);
    }
    final mapped = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: fixture.port,
      path: uri.path,
      query: uri.hasQuery ? uri.query : null,
    );
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final httpRequest = await client.openUrl(request.method, mapped);
      request.headers.forEach(httpRequest.headers.set);
      final body = request.bodyText;
      if (body != null) {
        final bytes = utf8.encode(body);
        final trimmed = body.trimLeft();
        final existingType = httpRequest.headers.contentType;
        final existingMime = existingType?.mimeType ?? '';
        if (!existingMime.contains('json') &&
            !existingMime.contains('x-www-form-urlencoded')) {
          httpRequest.headers.contentType = ContentType.parse(
            trimmed.startsWith('{') || trimmed.startsWith('[')
                ? 'application/json; charset=utf-8'
                : 'application/x-www-form-urlencoded; charset=utf-8',
          );
        }
        httpRequest.headers.contentLength = bytes.length;
        httpRequest.add(bytes);
      }
      final response = await httpRequest.close();
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
      }
      if (cancellation.isCancelled) {
        return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
      }
      final headers = <String, String>{};
      response.headers.forEach((name, values) {
        headers[name] = values.join(',');
      });
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return StreamRuleHttpResult.failure(
          StreamFetchStatus.httpError,
          statusCode: response.statusCode,
        );
      }
      return StreamRuleHttpResult.success(
        StreamRuleTransportResponse(
          statusCode: response.statusCode,
          bodyText: utf8.decode(bytes, allowMalformed: true),
          headers: headers,
          finalUri: uri,
        ),
      );
    } catch (_) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.unreachable);
    } finally {
      client.close(force: true);
    }
  }
}

/// Loopback session lease factory backed by a real HTTP probe/lease endpoint.
final class _LocalMediaLeaseFactory {
  _LocalMediaLeaseFactory(this.fixture);

  final _AutoFixtureServer fixture;
  int issued = 0;
  int releaseCalls = 0;
  final List<String> issuedPaths = <String>[];

  Future<StreamPlayIssuedLease> open(
    StreamMediaLeaseGrant grant, {
    required StreamTransport transport,
    required StreamAddressPolicy addressPolicy,
    required StreamRequestCancellation cancellation,
  }) async {
    final mediaPath = grant.mediaUri.path;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final probeUri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: fixture.port,
        path: mediaPath,
      );
      final request = await client.getUrl(probeUri);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final response = await request.close();
      await response.drain<void>();
      if (cancellation.isCancelled) {
        throw StateError('cancelled');
      }
      if (response.statusCode != 206 && response.statusCode != 200) {
        throw StateError('probe_status_${response.statusCode}');
      }
      final etag = response.headers.value(HttpHeaders.etagHeader)?.trim();
      if (etag == null ||
          !etag.startsWith('"') ||
          etag.startsWith('W/') ||
          !etag.endsWith('"')) {
        throw StateError('missing_strong_etag');
      }
      final token = fixture.registerLease(mediaPath);
      final filename = mediaPath.split('/').last;
      issued++;
      issuedPaths.add(mediaPath);
      return StreamPlayIssuedLease(
        uri: fixture.leaseUri(token, filename),
        evidence: StreamPlayAssetEvidence(
          strongEtag: etag,
          etagOrigin: grant.mediaUri.origin,
          etagResourcePath: mediaPath,
        ),
        release: () async {
          releaseCalls++;
          fixture.dropLease(token);
        },
      );
    } finally {
      client.close(force: true);
    }
  }
}

final class _TestClock {
  int nowMs = 0;
  int call() => nowMs;
}

final class _AutoHarness {
  _AutoHarness._({
    required this.root,
    required this.dataDir,
    required this.repo,
    required this.backend,
    required this.clock,
    required this.leases,
    required this.controller,
  });

  final Directory root;
  final VelaDataDir dataDir;
  final SqliteLibraryRepository repo;
  final MultiSourceTestBackend backend;
  final _TestClock clock;
  final _LocalMediaLeaseFactory leases;
  final VelaPlayerController controller;

  static Future<_AutoHarness> start(_AutoFixtureServer fixture) async {
    final root = await Directory.systemTemp.createTemp('vela-auto1-');
    final dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    final repo = await SqliteLibraryRepository.open(dataDir);
    final backend = MultiSourceTestBackend();
    final clock = _TestClock();
    final leases = _LocalMediaLeaseFactory(fixture);
    final controller = VelaPlayerController(
      playerBackend: backend,
      runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: repo,
      credentialStore: MemoryCredentialStore(),
      dataDir: dataDir,
      watchElapsedMs: clock.call,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
      streamHttpClient: _LocalRuleHttpClient(fixture),
      streamLeaseFactory: leases.open,
      streamBudgetConfig: const StreamOpenBudgetConfig(
        queryTimeout: Duration(seconds: 3),
        resolveTimeout: Duration(seconds: 3),
        outputTimeout: Duration(seconds: 3),
        totalTimeout: Duration(seconds: 8),
        feedbackDelay: Duration(milliseconds: 50),
      ),
      streamClock: () => DateTime.utc(2026, 12, 17, 12),
    );
    await controller.initialize();
    return _AutoHarness._(
      root: root,
      dataDir: dataDir,
      repo: repo,
      backend: backend,
      clock: clock,
      leases: leases,
      controller: controller,
    );
  }

  Future<void> close() async {
    controller.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20)).timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    await backend.dispose().timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    await repo.close().timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  }
}

StreamPlayIntent _intent({
  LogicalEpisodeKey? selected,
  Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)?
  onVerifiedPlayback,
}) {
  final chapters = <StreamPlayChapter>[
    _chapter(_s2e1, 1),
    _chapter(_s2e2, 2),
    _chapter(_s2e3, 3),
  ];
  return StreamPlayIntent(
    workId: _seriesId,
    chapters: chapters,
    selectedEpisode: selected ?? _s2e2,
    rules: _compiledRules,
    onVerifiedPlayback: onVerifiedPlayback,
  );
}

StreamPlayChapter _chapter(LogicalEpisodeKey key, int number) =>
    StreamPlayChapter(
      episode: key,
      query: StreamEpisodeQuery(
        aliases: <String>[_fixtureWord],
        seasonNumber: 2,
        kind: StreamEpisodeKind.episode,
        episodeNumber: number,
        episodeTitle: '第$number集',
      ),
      displayTitle: '第二季 第$number集',
      seriesTitle: _fixtureWord,
      seasonNumber: 2,
      episodeNumber: number,
      duration: const Duration(minutes: 24),
    );

PlaybackState _videoState(
  String uri,
  Duration position, {
  Duration duration = const Duration(minutes: 24),
}) => PlaybackState(
  status: PlaybackStatus.playing,
  currentUri: uri,
  position: position,
  duration: duration,
  tracks: _videoTrack,
);

PlaybackState _completedState(
  String uri, {
  Duration position = const Duration(minutes: 24),
  Duration duration = const Duration(minutes: 24),
  String? errorMessage,
}) => PlaybackState(
  status: PlaybackStatus.completed,
  currentUri: uri,
  position: position,
  duration: duration,
  tracks: _videoTrack,
  errorMessage: errorMessage,
);

Future<void> _waitUntil(
  bool Function() condition, {
  String reason = 'condition',
  Duration timeout = const Duration(seconds: 10),
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle([int milliseconds = 40]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<StreamSessionResult> _openWithVideoOutput(
  _AutoHarness h,
  StreamPlayIntent intent,
) async {
  final before = h.backend.openRequests.length;
  final future = h.controller.openStreamPlay(intent);
  await _waitUntil(
    () => h.backend.openRequests.length > before,
    reason: 'stream backend open',
  );
  final request = h.backend.openRequests.last;
  h.backend.emitState(
    _videoState(request.uri, request.startPosition + const Duration(milliseconds: 600)),
  );
  return future.timeout(const Duration(seconds: 12));
}

Future<void> _mountApp(WidgetTester tester, _AutoHarness h) async {
  await tester.binding.setSurfaceSize(const Size(1280, 720));
  await tester.pumpWidget(
    VelaDesktopApp(controller: h.controller, disposeController: false),
  );
  await tester.pump(const Duration(milliseconds: 50));
  for (var i = 0; i < 30; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  String reason = 'condition',
  Duration timeout = const Duration(seconds: 8),
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump();
}

Future<void> _allowAutoNextAttempt(
  WidgetTester tester,
  _AutoHarness h, {
  Duration window = const Duration(milliseconds: 500),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < window && h.backend.openRequests.length <= 1) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump();
}

Future<void> _awaitWidgetAction(
  WidgetTester tester,
  Future<void> future, {
  String reason = 'action',
  Duration timeout = const Duration(seconds: 10),
}) async {
  var done = false;
  Object? error;
  StackTrace? stack;
  future.then(
    (_) => done = true,
    onError: (Object e, StackTrace s) {
      done = true;
      error = e;
      stack = s;
    },
  );
  final watch = Stopwatch()..start();
  while (!done) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
  if (error != null) {
    Error.throwWithStackTrace(error!, stack ?? StackTrace.current);
  }
}

Future<void> _settleWidgetFrames(
  WidgetTester tester, {
  int cycles = 10,
}) async {
  for (var i = 0; i < cycles; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
}

Future<StreamSessionResult> _openWithVideoOutputWidget(
  WidgetTester tester,
  _AutoHarness h,
  StreamPlayIntent intent,
) async {
  final before = h.backend.openRequests.length;
  final future = h.controller.openStreamPlay(intent);
  var settled = false;
  StreamSessionResult? result;
  Object? error;
  StackTrace? stack;
  future.then(
    (value) {
      settled = true;
      result = value;
    },
    onError: (Object e, StackTrace s) {
      settled = true;
      error = e;
      stack = s;
    },
  );
  final watch = Stopwatch()..start();
  while (h.backend.openRequests.length <= before && !settled) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      fail(
        'Timed out waiting for stream backend open; rules=${_server.ruleRequests}',
      );
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
  if (!settled) {
    final request = h.backend.openRequests.last;
    h.backend.emitState(
      _videoState(
        request.uri,
        request.startPosition + const Duration(milliseconds: 600),
      ),
    );
    await tester.pump();
    while (!settled) {
      if (watch.elapsed > const Duration(seconds: 12)) {
        fail('Timed out waiting for openStreamPlay completion');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
  }
  if (error != null) {
    Error.throwWithStackTrace(error!, stack ?? StackTrace.current);
  }
  return result!;
}

Future<void> _disposeWidgetHarness(
  WidgetTester tester,
  _AutoHarness h,
) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  await tester.runAsync(h.close);
  await tester.binding.setSurfaceSize(null);
}

Future<void> _expectInvalidCompletionDoesNotAdvance(
  WidgetTester tester,
  String label,
  PlaybackState Function(String uri) buildState, {
  Duration observedDuration = const Duration(minutes: 24),
}) async {
  final h = await tester.runAsync(() => _AutoHarness.start(_server));
  if (h == null) fail('Failed to start harness');
  try {
    await _mountApp(tester, h);
    final opened = await _openWithVideoOutputWidget(tester, h, _intent());
    expect(opened.opened, isTrue);
    final uri = h.backend.openRequests.single.uri;
    h.backend.emitState(
      _videoState(uri, const Duration(seconds: 2), duration: observedDuration),
    );
    await tester.pump();
    h.backend.emitState(buildState(uri));
    await tester.pump();
    await _allowAutoNextAttempt(tester, h);
    expect(
      h.backend.openRequests,
      hasLength(1),
      reason: '$label must not skip to another episode',
    );
    expect(
      h.controller.multiSourcePlayback.activeLogicalEpisode,
      _s2e2,
      reason: '$label must keep the current episode',
    );
    expect(
      h.controller.localQueueSnapshot().currentIndex,
      1,
      reason: '$label must keep the current queue index',
    );
    expect(
      h.controller.playbackEndState,
      isNull,
      reason: '$label must not surface a natural completion end state',
    );
    expect(
      h.controller.playbackState.status,
      PlaybackStatus.error,
      reason: '$label must expose a recoverable error state',
    );
    expect(
      h.controller.playbackState.errorMessage?.trim(),
      isNotEmpty,
      reason: '$label must keep a user-recoverable error message',
    );
    expect(
      h.controller.activeToast,
      isNotNull,
      reason: '$label must surface a recoverable error notice',
    );
  } finally {
    await _disposeWidgetHarness(tester, h);
  }
}

late _AutoFixtureServer _server;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    HttpOverrides.global = null;
    final fixtureDir = _fixtureDirectory();
    final truth = Map<String, Object?>.from(
      jsonDecode(await File('${fixtureDir.path}/truth.json').readAsString())
          as Map,
    );
    final ruleText =
        await File('${fixtureDir.path}/kazumi_import.json').readAsString();
    final batch = const StreamRuleImporter().importJson(ruleText);
    if (batch.entries.length != 5) {
      throw StateError('Expected five tracked synthetic rules');
    }
    _compiledRules = <CompiledStreamRule>[
      for (final entry in batch.entries)
        if (entry.compiled != null)
          entry.compiled!
        else
          throw StateError('Tracked synthetic rule failed to compile'),
    ];
    _fixtureWord = truth['word'] as String;
    _server = _AutoFixtureServer(truth);
    await _server.start();
  });

  tearDownAll(() async {
    await _server.close();
  });

  setUp(() {
    HttpOverrides.global = null;
    _server.reset();
    _server.mediaVersion = 1;
  });

  test(
    'formal controller opens explicit S2E2 through real local HTTP rules, media lease and temp SQLite',
    () async {
      final h = await _AutoHarness.start(_server);
      try {
        final opened = await _openWithVideoOutput(h, _intent());
        expect(opened.opened, isTrue);
        expect(h.backend.openRequests, hasLength(1));
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e2);
        final queue = h.controller.localQueueSnapshot();
        expect(queue.entries, hasLength(3));
        expect(queue.currentIndex, 1);
        expect(queue.current?.logicalEpisodeKey, _s2e2);

        expect(
          _server.ruleRequests.any((request) => request.contains('/k1/find')),
          isTrue,
        );
        expect(
          _server.ruleRequests.any((request) => request.contains('/k4/find')),
          isTrue,
        );
        expect(
          _server.ruleRequests.any((request) => request.contains('/k4/detail/201')),
          isTrue,
        );
        expect(
          _server.ruleRequests.any(
            (request) =>
                request.contains('/k4/play/201/') &&
                request.contains('mp4-s2e2'),
          ),
          isTrue,
        );
        expect(_server.directMediaRequests, isNotEmpty);
        expect(h.leases.issued, 1);
        expect(h.leases.issuedPaths, <String>['/media/s2e2.mp4']);

        final leaseUri = Uri.parse(h.backend.openRequests.single.uri);
        expect(leaseUri.host, '127.0.0.1');
        expect(leaseUri.path, startsWith('/__lease__/'));
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final request = await client.getUrl(leaseUri);
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-31');
        final response = await request.close();
        final bytes = <int>[];
        await for (final chunk in response) {
          bytes.addAll(chunk);
        }
        expect(response.statusCode, 206);
        expect(
          bytes,
          _server.currentMediaBytes('/media/s2e2.mp4').sublist(0, 32),
        );
        expect(_server.leaseRequests, isNotEmpty);
        expect(
          queue.entries.every(
            (entry) =>
                !entry.item.locator.contains('127.0.0.1') &&
                !(entry.item.locator.contains('vela-fixture.invalid')),
          ),
          isTrue,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release on close',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets('Q09 output failure after handoff keeps an actionable end page', (tester) async {
    final h = (await tester.runAsync(() => _AutoHarness.start(_server)))!;
    try {
      await _mountApp(tester, h);
      final intent = _intent();
      final chosen = StreamPlayIntent(
        workId: intent.workId,
        selectedEpisode: intent.selectedEpisode,
        chapters: intent.chapters,
        rules: intent.rules,
        manualRuleId: intent.rules[3].document.id,
      );
      expect((await _openWithVideoOutputWidget(tester, h, chosen)).opened, isTrue);
      final first = h.backend.openRequests.single.uri;
      h.backend.emitState(_completedState(first));
      await _pumpUntil(tester, () => h.backend.openRequests.length == 2);
      h.backend.emitState(
        PlaybackState(
          status: PlaybackStatus.error,
          currentUri: h.backend.openRequests.last.uri,
          errorMessage: 'fixture rejected output',
        ),
      );
      await _pumpUntil(
        tester,
        () => h.controller.streamPlaybackSession.streamSessionBinding.navigationResult.value != null,
        reason: 'unconfirmed handoff result',
      );
      await _settleWidgetFrames(tester);
      expect(find.byKey(const ValueKey('playback-end-overlay')), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('换源'), findsOneWidget);
      expect(h.leases.releaseCalls, h.leases.issued);
    } finally {
      await _disposeWidgetHarness(tester, h);
    }
  });

  for (final action in ['hud', 'drawer', 'eof failure']) {
    testWidgets('Q04-09 $action uses the live stream queue', (tester) async {
      final h = (await tester.runAsync(() => _AutoHarness.start(_server)))!;
      try {
        await _mountApp(tester, h);
        expect((await _openWithVideoOutputWidget(tester, h, _intent())).opened, isTrue);
        // Let the light-theme curtain dim and lift within the same 350 ms.
        for (var frame = 0; frame < 10; frame++) {
          await tester.pump(const Duration(milliseconds: 35));
        }
        final uri = h.backend.openRequests.single.uri;
        if (action == 'eof failure') {
          _server.failRules = true;
          for (final seconds in [1435, 1437]) {
            h.backend.emitState(_videoState(uri, Duration(seconds: seconds)));
            await tester.pump();
          }
          h.backend.emitState(_completedState(uri, position: const Duration(milliseconds: 1438500)));
          await _pumpUntil(
            tester,
            () => find.byKey(const ValueKey('playback-end-overlay')).evaluate().isNotEmpty,
            reason: 'end page after failed auto advance',
          );
          expect(find.text('换源'), findsOneWidget);
          final requests = _server.ruleRequests.length;
          h.backend.emitState(_completedState(uri));
          await tester.pump(const Duration(seconds: 1));
          expect(_server.ruleRequests.length, requests);
          expect(h.backend.openRequests.length, 1);
          _server.failRules = false;
          await tester.tap(find.text('重试'));
        } else if (action == 'drawer') {
          await tester.tap(find.byKey(const ValueKey('osd-episode-queue')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.byKey(const ValueKey('queue-entry-0')));
        } else {
          await tester.tap(find.byIcon(Icons.skip_next_rounded).hitTestable().last);
        }
        await tester.pump();
        await _pumpUntil(tester, () => h.backend.openRequests.length == 2, reason: 'target open');
        expect(find.byKey(const ValueKey('stream-episode-feedback')), findsOneWidget);
        expect(find.text('取消'), findsWidgets);
        h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
        await _pumpUntil(
          tester,
          () => h.controller.streamPlaybackSession.streamSessionBinding.navigationResult.value?.opened == true,
        );
        expect(h.controller.localQueueSnapshot().currentIndex, action == 'drawer' ? 0 : 2);
        expect(h.controller.localQueueSnapshot().length, 3);
        expect(h.backend.openRequests, hasLength(2));
        expect(find.byKey(const ValueKey('stream-episode-feedback')), findsNothing);
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    });
  }

  testWidgets(
    'natural completion advances S2E2 to S2E3 exactly once and stops at last episode',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        expect(h.backend.openRequests, hasLength(1));
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e2);
        expect(h.controller.localQueueSnapshot().currentIndex, 1);
        final uri1 = h.backend.openRequests.single.uri;

        final completedTransitions = <String>[];
        PlaybackStatus? lastStatus;
        String? lastUri;
        void onChanged() {
          final state = h.controller.playbackState;
          final uri = state.currentUri ?? '';
          if (state.status == PlaybackStatus.completed &&
              (lastStatus != PlaybackStatus.completed || lastUri != uri)) {
            completedTransitions.add(uri);
          }
          lastStatus = state.status;
          lastUri = state.currentUri;
        }

        h.controller.addListener(onChanged);
        try {
          h.backend.emitState(_videoState(uri1, const Duration(seconds: 2)));
          await tester.pump();
          h.backend.emitState(_completedState(uri1));
          await tester.pump();
          h.backend.emitState(
            PlaybackState(
              status: PlaybackStatus.paused,
              currentUri: uri1,
              position: const Duration(minutes: 24),
              duration: const Duration(minutes: 24),
              tracks: _videoTrack,
            ),
          );
          await tester.pump();

          await _pumpUntil(
            tester,
            () => h.backend.openRequests.length >= 2,
            reason: 'auto-next S2E3 open',
          );
          expect(h.backend.openRequests, hasLength(2));
          final request2 = h.backend.openRequests[1];
          h.backend.emitState(
            _videoState(
              request2.uri,
              request2.startPosition + const Duration(milliseconds: 600),
            ),
          );
          await tester.pump();
          await _pumpUntil(
            tester,
            () =>
                h.controller.multiSourcePlayback.activeLogicalEpisode == _s2e3,
            reason: 'S2E3 active episode',
          );
          expect(h.controller.localQueueSnapshot().currentIndex, 2);
          expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e3);
          expect(
            completedTransitions,
            <String>[uri1],
            reason: 'S2E2 natural completion signal must be observed once',
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(h.backend.openRequests, hasLength(2));

          // A late duplicate completion for the previous URI must not advance
          // or re-enter the shell auto-next path.
          h.backend.emitState(_completedState(uri1));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(h.backend.openRequests, hasLength(2));

          // Last episode natural completion keeps the end state but cannot
          // auto-advance past S2E3.
          final uri2 = request2.uri;
          h.backend.emitState(
            _completedState(uri2, position: const Duration(minutes: 24)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            h.backend.openRequests,
            hasLength(2),
            reason: 'last episode must not auto-advance',
          );
          expect(h.controller.playbackEndState, isNotNull);
          expect(h.controller.playbackEndState!.canAutoAdvance, isFalse);
          expect(completedTransitions, <String>[uri1, uri2]);
        } finally {
          h.controller.removeListener(onChanged);
        }
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'near-end natural EOF 84900/85000 advances immediately and 64900/65000 stops at last episode',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final uri1 = h.backend.openRequests.single.uri;
        final identity1 =
            h.controller.multiSourcePlayback.activePartitionIdentity;
        expect(identity1, isNotNull);
        final completedTransitions = <String>[];
        PlaybackStatus? lastStatus;
        String? lastUri;
        void onChanged() {
          final state = h.controller.playbackState;
          final uri = state.currentUri ?? '';
          if (state.status == PlaybackStatus.completed &&
              (lastStatus != PlaybackStatus.completed || lastUri != uri)) {
            completedTransitions.add(uri);
          }
          lastStatus = state.status;
          lastUri = state.currentUri;
        }

        h.controller.addListener(onChanged);
        try {
          h.clock.nowMs = 3000;
          h.backend.emitState(
            _videoState(
              uri1,
              const Duration(milliseconds: 3600),
              duration: const Duration(milliseconds: 85000),
            ),
          );
          await _settleWidgetFrames(tester, cycles: 2);
          h.clock.nowMs = 4000;
          h.backend.emitState(
            _videoState(
              uri1,
              const Duration(milliseconds: 84600),
              duration: const Duration(milliseconds: 85000),
            ),
          );
          await tester.pump();
          h.clock.nowMs = 4300;
          h.backend.emitState(
            _videoState(
              uri1,
              const Duration(milliseconds: 84900),
              duration: const Duration(milliseconds: 85000),
            ),
          );
          await tester.pump();
          h.backend.emitState(
            _completedState(
              uri1,
              position: const Duration(milliseconds: 84900),
              duration: const Duration(milliseconds: 85000),
            ),
          );
          await tester.pump();
          h.backend.emitState(
            PlaybackState(
              status: PlaybackStatus.paused,
              currentUri: uri1,
              position: const Duration(milliseconds: 84900),
              duration: const Duration(milliseconds: 85000),
              tracks: _videoTrack,
            ),
          );
          await tester.pump();
          await _pumpUntil(
            tester,
            () => h.backend.openRequests.length >= 2,
            reason: 'immediate auto-next within bounded tail tolerance',
            timeout: const Duration(seconds: 3),
          );
          expect(h.backend.openRequests, hasLength(2));
          expect(completedTransitions, <String>[uri1]);
          await tester.runAsync(
            () => h.controller.multiSourcePlayback.drainPendingCommits(),
          );
          final saved = await tester.runAsync(
            () => h.repo.readStreamProgress(identity1!),
          );
          expect(saved, isNotNull);
          expect(saved!.completed, isTrue);
          expect(saved.positionMs, 84900);
          expect(saved.durationMs, 85000);

          final request2 = h.backend.openRequests[1];
          h.clock.nowMs = 90000;
          h.backend.emitState(
            _videoState(
              request2.uri,
              request2.startPosition + const Duration(milliseconds: 600),
              duration: const Duration(milliseconds: 65000),
            ),
          );
          await tester.pump();
          await _pumpUntil(
            tester,
            () =>
                h.controller.multiSourcePlayback.activeLogicalEpisode == _s2e3,
            reason: 'S2E3 active after near-end natural EOF',
            timeout: const Duration(seconds: 5),
          );
          h.clock.nowMs = 93000;
          h.backend.emitState(
            _videoState(
              request2.uri,
              const Duration(milliseconds: 3600),
              duration: const Duration(milliseconds: 65000),
            ),
          );
          await _settleWidgetFrames(tester, cycles: 2);
          h.clock.nowMs = 94000;
          h.backend.emitState(
            _videoState(
              request2.uri,
              const Duration(milliseconds: 63600),
              duration: const Duration(milliseconds: 65000),
            ),
          );
          await tester.pump();
          h.clock.nowMs = 94300;
          h.backend.emitState(
            _videoState(
              request2.uri,
              const Duration(milliseconds: 64900),
              duration: const Duration(milliseconds: 65000),
            ),
          );
          await tester.pump();
          final identity2 =
              h.controller.multiSourcePlayback.activePartitionIdentity;
          expect(identity2, isNotNull);
          h.backend.emitState(
            _completedState(
              request2.uri,
              position: const Duration(milliseconds: 64900),
              duration: const Duration(milliseconds: 65000),
            ),
          );
          await tester.pump();
          await _settleWidgetFrames(tester, cycles: 15);
          expect(h.backend.openRequests, hasLength(2));
          expect(h.controller.playbackEndState, isNotNull);
          expect(h.controller.playbackEndState!.canAutoAdvance, isFalse);
          expect(completedTransitions, <String>[uri1, request2.uri]);
          await tester.runAsync(
            () => h.controller.multiSourcePlayback.drainPendingCommits(),
          );
          final savedLast = await tester.runAsync(
            () => h.repo.readStreamProgress(identity2!),
          );
          expect(savedLast, isNotNull);
          expect(savedLast!.completed, isTrue);
          expect(savedLast.positionMs, 64900);
          expect(savedLast.durationMs, 65000);
        } finally {
          h.controller.removeListener(onChanged);
        }
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'short read error EOF must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'short read error EOF',
        (uri) => _completedState(
          uri,
          position: const Duration(seconds: 30),
          duration: const Duration(minutes: 24),
          errorMessage: 'short read: unexpected EOF',
        ),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'short read 6006/84009 outside tail tolerance must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'short read 6006/84009',
        (uri) => _completedState(
          uri,
          position: const Duration(milliseconds: 6006),
          duration: const Duration(milliseconds: 84009),
        ),
        observedDuration: const Duration(milliseconds: 84009),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'truncated 80000/85000 outside tail tolerance must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'truncated 80000/85000',
        (uri) => _completedState(
          uri,
          position: const Duration(milliseconds: 80000),
          duration: const Duration(milliseconds: 85000),
        ),
        observedDuration: const Duration(milliseconds: 85000),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'truncated tail completion must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'truncated tail completion',
        (uri) => _completedState(
          uri,
          position: const Duration(minutes: 23),
          duration: const Duration(minutes: 24),
        ),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'fake zero-progress completion must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'fake zero-progress completion',
        (uri) => _completedState(
          uri,
          position: Duration.zero,
          duration: const Duration(minutes: 24),
        ),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'unknown duration completion must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'unknown duration completion',
        (uri) => _completedState(
          uri,
          position: const Duration(minutes: 24),
          duration: Duration.zero,
        ),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'disconnect error completion must not auto-advance',
    (WidgetTester tester) async {
      await _expectInvalidCompletionDoesNotAdvance(
        tester,
        'disconnect error completion',
        (uri) => _completedState(
          uri,
          position: const Duration(minutes: 24),
          duration: const Duration(minutes: 24),
          errorMessage: 'stream disconnected: connection reset',
        ),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'closing current media must not auto-advance',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final uri = h.backend.openRequests.single.uri;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 2)));
        await tester.pump();
        final closeFuture = h.controller.closeCurrentMedia();
        var closed = false;
        Object? closeError;
        StackTrace? closeStack;
        closeFuture.then(
          (_) => closed = true,
          onError: (Object error, StackTrace stack) {
            closed = true;
            closeError = error;
            closeStack = stack;
          },
        );
        final closeWatch = Stopwatch()..start();
        while (!closed) {
          if (closeWatch.elapsed > const Duration(seconds: 10)) {
            fail('Timed out waiting for closeCurrentMedia');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        if (closeError != null) {
          Error.throwWithStackTrace(
            closeError!,
            closeStack ?? StackTrace.current,
          );
        }
        await tester.pump();
        h.backend.emitState(_completedState(uri));
        await tester.pump();
        await _allowAutoNextAttempt(
          tester,
          h,
          window: const Duration(milliseconds: 300),
        );
        expect(h.backend.openRequests, hasLength(1));
        expect(h.controller.playbackEndState, isNull);
        expect(
          h.controller.multiSourcePlayback.activeLogicalEpisode,
          isNull,
        );
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'manual next/previous through formal controller uses the same stream session',
    () async {
      final h = await _AutoHarness.start(_server);
      try {
        final opened = await _openWithVideoOutput(h, _intent());
        expect(opened.opened, isTrue);
        expect(h.backend.openRequests, hasLength(1));

        final nextFuture = h.controller.playNextLocalEpisode(silent: true);
        await _waitUntil(
          () => h.backend.openRequests.length == 2,
          reason: 'manual next stream open',
        );
        final nextRequest = h.backend.openRequests[1];
        h.backend.emitState(
          _videoState(
            nextRequest.uri,
            nextRequest.startPosition + const Duration(milliseconds: 600),
          ),
        );
        await nextFuture.timeout(const Duration(seconds: 12));
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e3);
        expect(h.controller.localQueueSnapshot().currentIndex, 2);
        expect(h.backend.openRequests, hasLength(2));
        expect(h.leases.releaseCalls, 1);

        // A late completion from the manually replaced episode must not
        // trigger another navigation or overwrite the active episode.
        h.backend.emitState(_completedState(h.backend.openRequests[0].uri));
        await _settle(60);
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e3);
        expect(h.controller.localQueueSnapshot().currentIndex, 2);
        expect(h.backend.openRequests, hasLength(2));

        await h.controller.playNextLocalEpisode(silent: true).timeout(
          const Duration(seconds: 5),
        );
        expect(h.backend.openRequests, hasLength(2));

        final previousFuture = h.controller.playPreviousLocalEpisode();
        await _waitUntil(
          () => h.backend.openRequests.length == 3,
          reason: 'manual previous stream open',
        );
        final previousRequest = h.backend.openRequests[2];
        h.backend.emitState(
          _videoState(
            previousRequest.uri,
            previousRequest.startPosition + const Duration(milliseconds: 600),
          ),
        );
        await previousFuture.timeout(const Duration(seconds: 12));
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e2);
        expect(h.controller.localQueueSnapshot().currentIndex, 1);
        expect(h.backend.openRequests, hasLength(3));
        expect(h.leases.releaseCalls, 2);

        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 3,
          reason: 'lease release on final close',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'progress reopen resumes the same strong-ETag version through temp SQLite',
    () async {
      final h = await _AutoHarness.start(_server);
      try {
        final intent = _intent();
        final first = await _openWithVideoOutput(h, intent);
        expect(first.opened, isTrue);
        final identity = h.controller.multiSourcePlayback.activePartitionIdentity;
        expect(identity, isNotNull);
        expect(identity!.assetRevision, isNotNull);
        final uri = h.backend.openRequests.single.uri;
        h.clock.nowMs = 30000;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 30)));
        await _settle(80);
        await h.controller.multiSourcePlayback.drainPendingCommits();
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release before reopen',
        );
        final saved = await h.repo.readStreamProgress(identity);
        expect(saved, isNotNull);
        expect(saved!.positionMs, greaterThanOrEqualTo(30000));

        final second = await _openWithVideoOutput(h, intent);
        expect(second.opened, isTrue);
        expect(h.backend.openRequests, hasLength(2));
        expect(
          h.backend.openRequests[1].startPosition.inMilliseconds,
          saved.positionMs,
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.ownBreakpoint,
        );
        expect(h.leases.issued, 2);
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'lease release after reopened close',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'different strong-ETag content version must not inherit earlier progress',
    () async {
      final h = await _AutoHarness.start(_server);
      try {
        final intent = _intent();
        final first = await _openWithVideoOutput(h, intent);
        expect(first.opened, isTrue);
        final firstIdentity =
            h.controller.multiSourcePlayback.activePartitionIdentity;
        expect(firstIdentity, isNotNull);
        expect(firstIdentity!.assetRevision, isNotNull);
        final uri = h.backend.openRequests.single.uri;
        h.clock.nowMs = 30000;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 30)));
        await _settle(80);
        await h.controller.multiSourcePlayback.drainPendingCommits();
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release before version switch',
        );
        final saved = await h.repo.readStreamProgress(firstIdentity);
        expect(saved, isNotNull);
        expect(saved!.positionMs, greaterThanOrEqualTo(30000));

        _server.mediaVersion = 2;
        final second = await _openWithVideoOutput(h, intent);
        expect(second.opened, isTrue);
        expect(h.backend.openRequests, hasLength(2));
        expect(
          h.backend.openRequests[1].startPosition,
          Duration.zero,
          reason: 'different content version must zero-start',
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.zeroStart,
        );
        final secondIdentity =
            h.controller.multiSourcePlayback.activePartitionIdentity;
        expect(secondIdentity, isNotNull);
        expect(
          secondIdentity!.assetRevision,
          isNot(firstIdentity.assetRevision),
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'lease release after version two close',
        );

        _server.mediaVersion = 1;
        final third = await _openWithVideoOutput(h, intent);
        expect(third.opened, isTrue);
        expect(h.backend.openRequests, hasLength(3));
        expect(
          h.backend.openRequests[2].startPosition.inMilliseconds,
          saved.positionMs,
          reason: 'original version progress remains isolated and resumable',
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.ownBreakpoint,
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'seek to fake tail progress must not auto-advance and must preserve reliable progress',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final identity =
            h.controller.multiSourcePlayback.activePartitionIdentity;
        expect(identity, isNotNull);
        final uri = h.backend.openRequests.single.uri;

        h.clock.nowMs = 30000;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 30)));
        await tester.pump();
        await _settleWidgetFrames(tester);
        await tester.runAsync(
          () => h.controller.multiSourcePlayback.drainPendingCommits(),
        );

        await _awaitWidgetAction(
          tester,
          h.controller.seekTo(const Duration(minutes: 23, seconds: 58)),
          reason: 'seek to fake tail',
        );
        await tester.pump();
        h.backend.emitState(
          _videoState(uri, const Duration(minutes: 23, seconds: 58)),
        );
        await tester.pump();
        h.backend.emitState(_completedState(uri));
        await tester.pump();
        await _allowAutoNextAttempt(
          tester,
          h,
          window: const Duration(milliseconds: 400),
        );

        expect(
          h.backend.openRequests,
          hasLength(1),
          reason: 'seek/fake tail completion must not skip to the next episode',
        );
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e2);
        expect(h.controller.localQueueSnapshot().currentIndex, 1);
        expect(h.controller.playbackEndState, isNull);
        expect(h.controller.playbackState.status, PlaybackStatus.error);
        expect(h.controller.playbackState.errorMessage?.trim(), isNotEmpty);
        expect(h.controller.activeToast, isNotNull);

        await tester.runAsync(
          () => h.controller.multiSourcePlayback.drainPendingCommits(),
        );
        final saved = await tester.runAsync(
          () => h.repo.readStreamProgress(identity!),
        );
        expect(saved, isNotNull);
        expect(saved!.positionMs, greaterThanOrEqualTo(30000));
        expect(saved.completed, isFalse);
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'trusted tail progress after seek may naturally advance',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final uri = h.backend.openRequests.single.uri;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 2)));
        await tester.pump();

        await _awaitWidgetAction(
          tester,
          h.controller.seekTo(const Duration(minutes: 23, seconds: 56)),
          reason: 'seek to tail start',
        );
        await tester.pump();
        h.backend.emitState(
          _videoState(uri, const Duration(minutes: 23, seconds: 56)),
        );
        await tester.pump();
        h.backend.emitState(
          _videoState(uri, const Duration(minutes: 23, seconds: 57)),
        );
        await tester.pump();
        h.backend.emitState(_completedState(uri));
        await tester.pump();

        await _pumpUntil(
          tester,
          () => h.backend.openRequests.length >= 2,
          reason: 'auto-next after trusted tail progress',
        );
        final nextRequest = h.backend.openRequests[1];
        h.backend.emitState(
          _videoState(
            nextRequest.uri,
            nextRequest.startPosition + const Duration(milliseconds: 600),
          ),
        );
        await tester.pump();
        await _pumpUntil(
          tester,
          () => h.controller.multiSourcePlayback.activeLogicalEpisode == _s2e3,
          reason: 'S2E3 active after trusted tail',
        );
        expect(h.backend.openRequests, hasLength(2));
        expect(h.controller.localQueueSnapshot().currentIndex, 2);
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'late completion after an error must not advance or clear recoverable error',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final uri = h.backend.openRequests.single.uri;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 2)));
        await tester.pump();
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.error,
            currentUri: uri,
            position: const Duration(seconds: 2),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
            errorMessage: 'connection reset',
          ),
        );
        await tester.pump();
        await _settleWidgetFrames(tester);
        h.backend.emitState(_completedState(uri));
        await tester.pump();
        await _allowAutoNextAttempt(
          tester,
          h,
          window: const Duration(milliseconds: 400),
        );
        expect(
          h.backend.openRequests,
          hasLength(1),
          reason: 'late completion after error must not skip',
        );
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e2);
        expect(h.controller.localQueueSnapshot().currentIndex, 1);
        expect(h.controller.playbackEndState, isNull);
        expect(h.controller.playbackState.status, PlaybackStatus.error);
        expect(h.controller.playbackState.errorMessage?.trim(), isNotEmpty);
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'duplicate and out-of-order natural completion advances exactly once',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final uri1 = h.backend.openRequests.single.uri;
        h.backend.emitState(_videoState(uri1, const Duration(seconds: 2)));
        await tester.pump();
        h.backend.emitState(_completedState(uri1));
        h.backend.emitState(_completedState(uri1));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => h.backend.openRequests.length >= 2,
          reason: 'single auto-next for duplicate completion',
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(h.backend.openRequests, hasLength(2));
        final uri2 = h.backend.openRequests[1].uri;
        h.backend.emitState(
          _videoState(
            uri2,
            h.backend.openRequests[1].startPosition +
                const Duration(milliseconds: 600),
          ),
        );
        await tester.pump();
        await _pumpUntil(
          tester,
          () => h.controller.multiSourcePlayback.activeLogicalEpisode == _s2e3,
          reason: 'S2E3 active for duplicate test',
        );

        h.backend.emitState(_completedState(uri1));
        await tester.pump();
        h.backend.emitState(_completedState(uri2));
        h.backend.emitState(_completedState(uri2));
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.paused,
            currentUri: uri2,
            position: const Duration(minutes: 24),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
          ),
        );
        await _settleWidgetFrames(tester, cycles: 20);
        expect(h.backend.openRequests, hasLength(2));
        expect(h.controller.multiSourcePlayback.activeLogicalEpisode, _s2e3);
        expect(h.controller.playbackEndState, isNotNull);
        expect(h.controller.playbackEndState!.canAutoAdvance, isFalse);
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'duplicate rejected completion keeps one recoverable error without advancing',
    (WidgetTester tester) async {
      final h = await tester.runAsync(() => _AutoHarness.start(_server));
      if (h == null) fail('Failed to start harness');
      try {
        await _mountApp(tester, h);
        final opened = await _openWithVideoOutputWidget(tester, h, _intent());
        expect(opened.opened, isTrue);
        final uri = h.backend.openRequests.single.uri;
        h.backend.emitState(_videoState(uri, const Duration(seconds: 2)));
        await tester.pump();
        final truncated = _completedState(
          uri,
          position: const Duration(minutes: 23),
          duration: const Duration(minutes: 24),
        );
        h.backend.emitState(truncated);
        await tester.pump();
        await _allowAutoNextAttempt(
          tester,
          h,
          window: const Duration(milliseconds: 400),
        );
        expect(h.backend.openRequests, hasLength(1));
        expect(h.controller.playbackState.status, PlaybackStatus.error);
        expect(h.controller.playbackState.errorMessage?.trim(), isNotEmpty);
        expect(h.controller.activeToast, isNotNull);

        final toastId = h.controller.activeToast!.id;
        h.backend.emitState(truncated);
        h.backend.emitState(truncated);
        await tester.pump();
        await _settleWidgetFrames(tester, cycles: 20);
        expect(h.backend.openRequests, hasLength(1));
        expect(h.controller.playbackEndState, isNull);
        expect(h.controller.playbackState.status, PlaybackStatus.error);
        expect(h.controller.playbackState.errorMessage?.trim(), isNotEmpty);
        expect(h.controller.activeToast, isNotNull);
        expect(h.controller.activeToast!.id, toastId);
      } finally {
        await _disposeWidgetHarness(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
