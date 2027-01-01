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

  bool _sameOrigin(Uri a, Uri b) =>
      a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      a.port == b.port;

  Uri map(Uri uri) {
    if (uri.userInfo.isNotEmpty ||
        !_sameOrigin(uri, syntheticOrigin) ||
        uri.path.contains('..') ||
        uri.path.contains('\\')) {
      throw StateError('blocked_origin: ${uri.scheme}://${uri.host}:${uri.port}');
    }
    return uri.replace(
      scheme: loopbackOrigin.scheme,
      host: loopbackOrigin.host,
      port: loopbackOrigin.port,
    );
  }

  Future<_RawResponse> requestRaw(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
  }) async {
    final request = await _client.openUrl('GET', map(uri));
    headers.forEach(request.headers.set);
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
    final httpRequest = await _client.openUrl(request.method, map(request.uri));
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

Directory _packageRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 8; i++) {
    if (File('${dir.path}/test/fixtures/stream/truth.json').existsSync()) {
      return dir;
    }
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  throw StateError('package_root_not_found');
}

File _labScript() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 8; i++) {
    final candidate = File('${dir.path}/tool/vela_qa_mcp/lab.mjs');
    if (candidate.existsSync()) return candidate;
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  throw StateError('lab_script_not_found');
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
  late Process serverProcess;
  late StreamSubscription<String> stdoutSub;
  late StreamSubscription<String> stderrSub;
  late _OriginMappingTransport transport;
  late Uri syntheticOrigin;
  late Map<String, Object?> fixtureTruth;

  setUpAll(() async {
    HttpOverrides.global = null;
    final fixturePath = Platform.environment['VELA_STREAM_LAB_FIXTURE_DIR'];
    if (fixturePath == null || fixturePath.trim().isEmpty) {
      throw StateError(
        'VELA_STREAM_LAB_FIXTURE_DIR must point to an external Node lab fixture directory',
      );
    }
    final fixtureDir = Directory(fixturePath);
    final truthFile = File('${fixtureDir.path}/truth.json');
    if (!truthFile.existsSync()) {
      throw StateError('fixture truth.json missing under VELA_STREAM_LAB_FIXTURE_DIR');
    }
    fixtureTruth = Map<String, Object?>.from(
      jsonDecode(await truthFile.readAsString()) as Map,
    );
    final trackedTruthFile = File(
      '${_packageRoot().path}/test/fixtures/stream/truth.json',
    );
    final trackedTruth = Map<String, Object?>.from(
      jsonDecode(await trackedTruthFile.readAsString()) as Map,
    );
    syntheticOrigin = Uri.parse(trackedTruth['syntheticOrigin'] as String);

    serverProcess = await Process.start(
      'node',
      <String>[_labScript().path, 'serve', fixtureDir.path],
      workingDirectory: _labScript().parent.path,
    );
    final firstLine = Completer<String>();
    final lines = <String>[];
    final errors = StringBuffer();
    stdoutSub = serverProcess.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      lines.add(line);
      if (!firstLine.isCompleted) firstLine.complete(line);
    });
    stderrSub = serverProcess.stderr.transform(utf8.decoder).listen(errors.write);
    final line = await firstLine.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        serverProcess.kill();
        throw StateError('lab_server_start_timeout stderr=$errors');
      },
    );
    final payload = jsonDecode(line) as Map<String, Object?>;
    if (payload['status'] != 'LISTENING') {
      serverProcess.kill();
      throw StateError('lab_server_start_failed: $line stderr=$errors');
    }
    final loopbackOrigin = Uri.parse(payload['url']! as String);
    expect(loopbackOrigin.scheme, 'http');
    expect(loopbackOrigin.host, '127.0.0.1');
    expect(loopbackOrigin.hasPort, isTrue);
    transport = _OriginMappingTransport(
      syntheticOrigin: syntheticOrigin,
      loopbackOrigin: loopbackOrigin,
    );
  });

  tearDownAll(() async {
    transport.close();
    await stdoutSub.cancel();
    await stderrSub.cancel();
    serverProcess.kill(ProcessSignal.sigterm);
    try {
      await serverProcess.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      serverProcess.kill(ProcessSignal.sigkill);
      await serverProcess.exitCode.timeout(const Duration(seconds: 2));
    }
  });

  test('real Node lab media: two seasons, play page, MP4 Range and HLS through synthetic origin',
      () async {
    final packageRoot = _packageRoot();
    final ruleText = await File(
      '${packageRoot.path}/test/fixtures/stream/kazumi_import.json',
    ).readAsString();
    final batch = importer.importJson(ruleText);
    expect(batch.entries, hasLength(5));
    expect(
      batch.entries.map((entry) => entry.disposition),
      everyElement(StreamRuleImportDisposition.added),
    );
    final fourth = batch.entries[3].compiled!;
    final word = fixtureTruth['word'] as String;
    final titles = (fixtureTruth['titles'] as Map)
        .map((key, value) => MapEntry(key.toString(), value.toString()));
    final files = (fixtureTruth['files'] as Map)
        .map((key, value) => MapEntry(key.toString(), value.toString()));

    final searchResponse = await transport.send(
      adapter.buildSearchRequest(fourth, keyword: word),
    );
    expect(searchResponse.statusCode, 200);
    final items = adapter.parseSearchResponse(fourth, searchResponse);
    expect(items.map((item) => item.name).toList(), <String>[
      titles['101']!,
      titles['201']!,
    ]);
    final chapterResponse = await transport.send(
      adapter.buildChapterRequest(fourth, source: items.first.source!),
    );
    expect(chapterResponse.statusCode, 200);
    final roads =
        adapter.parseChapterRoadsResponse(fourth, chapterResponse);
    expect(roads, hasLength(2));
    for (final road in roads) {
      expect(road.episodes, hasLength(3));
    }

    final mp4PageRequest = adapter.buildEpisodePageRequest(
      fourth,
      source: items.first.source!,
      chapter: roads[0].episodes.first,
    );
    final mp4Page = await transport.send(mp4PageRequest);
    expect(mp4Page.statusCode, 200);
    final mp4Uri = mp4PageRequest.uri.resolve(
      _videoSrcFromHtml(mp4Page.bodyText),
    );
    final full = await transport.requestRaw(mp4Uri);
    expect(full.status, 200);
    expect(
      sha256.convert(full.bytes).toString(),
      files['s1e1.mp4'],
    );
    final ranged = await transport.requestRaw(
      mp4Uri,
      headers: const <String, String>{'Range': 'bytes=0-31'},
    );
    expect(ranged.status, 206);
    expect(ranged.header('content-range'), 'bytes 0-31/${full.bytes.length}');
    expect(ranged.bytes, full.bytes.sublist(0, 32));
    final unsatisfied = await transport.requestRaw(
      mp4Uri,
      headers: const <String, String>{'Range': 'bytes=99999999-'},
    );
    expect(unsatisfied.status, 416);

    final hlsPageRequest = adapter.buildEpisodePageRequest(
      fourth,
      source: items.first.source!,
      chapter: roads[1].episodes.first,
    );
    final hlsPage = await transport.send(hlsPageRequest);
    expect(hlsPage.statusCode, 200);
    final hlsUri = hlsPageRequest.uri.resolve(
      _videoSrcFromHtml(hlsPage.bodyText),
    );
    expect(hlsUri.path, '/media/hls/s1e1/media.m3u8');
    final playlist = await transport.requestRaw(hlsUri);
    expect(playlist.status, 200);
    final playlistText = playlist.text;
    expect(playlistText, contains('#EXT-X-ENDLIST'));
    final segmentLines = playlistText
        .split(RegExp(r'\r?\n'))
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .toList();
    expect(segmentLines, isNotEmpty);
    for (final line in segmentLines) {
      expect(line.startsWith('/'), isFalse);
      final segmentUri = hlsUri.resolve(line);
      final segment = await transport.requestRaw(segmentUri);
      expect(segment.status, 200);
      final key = segmentUri.path.replaceFirst('/media/', '');
      expect(
        sha256.convert(segment.bytes).toString(),
        files[key],
      );
    }
  });
}
