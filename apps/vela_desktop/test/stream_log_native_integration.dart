import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeSurfaceHost;

class _Headless extends ControlCenterFakeSurfaceHost {
  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.texture;

  @override
  Future<int?> acquireNativeHandle() async => null;
}

Future<bool> _waitUntil(bool Function() condition, Duration timeout) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed >= timeout) return false;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  return true;
}

Future<Directory> _privateDir(String name) async {
  final tmp = Platform.environment['TMP'] ?? Directory.systemTemp.path;
  final dir = Directory(p.join(tmp, 'loga-$name-${DateTime.now().microsecondsSinceEpoch}'));
  await dir.create(recursive: true);
  addTearDown(() async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('configured mpvLogFile mirrors sanitized lease logs without tokens', () async {
    final fixtureRoot = Platform.environment['VELA_HLS_FIXTURE_ROOT'];
    final qaRoot = Platform.environment['VELA_QA_ROOT'];
    if (fixtureRoot == null || fixtureRoot.isEmpty) {
      throw StateError('VELA_HLS_FIXTURE_ROOT is required');
    }
    if (qaRoot == null || qaRoot.isEmpty) {
      throw StateError('VELA_QA_ROOT is required');
    }
    final libmpvPath = p.join(qaRoot, 'dev', 'libmpv-2.dll');
    expect(File(libmpvPath).existsSync(), isTrue);
    final master = File(p.join(fixtureRoot, 'master.m3u8')).readAsStringSync();
    final media = File(p.join(fixtureRoot, 'media.m3u8')).readAsStringSync();
    final segments = <String, Uint8List>{};
    for (final line in media.split('\n')) {
      final name = line.trim();
      if (name.endsWith('.ts')) {
        segments[name] = File(p.join(fixtureRoot, name)).readAsBytesSync();
      }
    }
    expect(segments, isNotEmpty);

    final hits = <String>[];
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      try {
        final path = request.uri.path;
        hits.add(path);
        if (path == '/hls/master.m3u8' || path == '/hls/media.m3u8') {
          request.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
          request.response.write(
            path.endsWith('master.m3u8') ? master : media,
          );
        } else if (path.startsWith('/hls/')) {
          final bytes = segments[path.substring('/hls/'.length)];
          if (bytes != null) {
            request.response.headers.contentType = ContentType('video', 'mp2t');
            request.response.add(bytes);
          } else {
            request.response.statusCode = 404;
          }
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {}
      }
    });
    addTearDown(() => upstream.close(force: true));

    final transport = StreamTransport(
      allowedHosts: const {'127.0.0.1'},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(
        allowInsecureHttp: true,
      ),
      timeout: const Duration(seconds: 5),
      maxResponseBytes: 4 * 1024 * 1024,
      maxConcurrentRequests: 4,
      minimumRequestInterval: Duration.zero,
    );
    addTearDown(transport.close);
    final lease = await StreamMediaLease.start(
      transport: transport,
      sourceUri: Uri.parse(
        'http://127.0.0.1:${upstream.port}/hls/master.m3u8',
      ),
      timeout: const Duration(seconds: 10),
      maxResourceBytes: 4 * 1024 * 1024,
      maxConcurrentRequests: 2,
    );
    addTearDown(lease.release);
    final sessionToken = lease.manifestUri.pathSegments.first;

    final dir = await _privateDir('lease');
    final logPath = p.join(dir.path, 'mpv.log');
    final backend = LibmpvPlanBPlayerBackend(
      surfaceHost: _Headless(),
      mpvLogFile: logPath,
    );
    final backendLogs = <String>[];
    final logSub = backend.logStream.listen(
      (entry) => backendLogs.add('${entry.prefix} ${entry.message}'),
    );
    String? openError;
    var hitsAtStop = 0;
    try {
      await backend.initialize(
        PlayerBackendConfig(
          libmpvPath: libmpvPath,
          vo: 'null',
          audioOutput: 'null',
          gpuApi: 'vulkan',
          hwdec: 'no',
          logLevel: BackendLogLevel.debug,
        ),
      );
      try {
        await backend
            .open(
              MediaOpenRequest(
                uri: lease.manifestUri.toString(),
                autoPlay: true,
              ),
            )
            .timeout(const Duration(seconds: 15));
      } catch (error) {
        openError = error.runtimeType.toString();
      }
      expect(openError, isNull);
      await _waitUntil(
        () => segments.keys.every((name) => hits.contains('/hls/$name')),
        const Duration(seconds: 8),
      );
      expect(
        hits.toSet(),
        containsAll(<String>[
          '/hls/master.m3u8',
          '/hls/media.m3u8',
          for (final name in segments.keys) '/hls/$name',
        ]),
      );
      await _waitUntil(
        () => backend.currentState.position > Duration.zero,
        const Duration(seconds: 5),
      );
      expect(backend.currentState.position, greaterThan(Duration.zero));
      await backend.stop();
      hitsAtStop = hits.length;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(hits.length, hitsAtStop);
    } finally {
      await logSub.cancel();
      try {
        await backend.dispose();
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await lease.release();
    }

    final logFile = File(logPath);
    final logText = logFile.existsSync() ? logFile.readAsStringSync() : '';
    final combinedLogs = '${backendLogs.join('\n')}\n$logText';
    final facts = <String, Object?>{
      'case': 'configured_log_file_sanitized',
      'log_file_exists': logFile.existsSync(),
      'log_file_bytes': logFile.existsSync() ? logFile.lengthSync() : 0,
      'session_token_in_logs': combinedLogs.contains(sessionToken),
      'loopback_url_in_logs': combinedLogs.contains('http://127.0.0.1'),
      'upstream_total': hits.length,
      'post_stop_new_requests': hits.length - hitsAtStop,
    };
    stdout.writeln('LOG1_FACTS ${jsonEncode(facts)}');
    final logRoot = Platform.environment['LOG1_LOG_ROOT'];
    if (logRoot != null && logRoot.isNotEmpty) {
      Directory(logRoot).createSync(recursive: true);
      File(
        p.join(logRoot, 'lease_log_facts.json'),
      ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(facts));
    }
    expect(logFile.existsSync(), isTrue);
    expect(combinedLogs.contains(sessionToken), isFalse);
    expect(combinedLogs.contains('http://127.0.0.1'), isFalse);
    expect(backend.currentState.currentUri?.contains(sessionToken) ?? false, isFalse);
  });

  test('protected canary headers never enter configured log file or log stream', () async {
    final qaRoot = Platform.environment['VELA_QA_ROOT'];
    if (qaRoot == null || qaRoot.isEmpty) {
      throw StateError('VELA_QA_ROOT is required');
    }
    final libmpvPath = p.join(qaRoot, 'dev', 'libmpv-2.dll');
    final videoFile = File(p.join(qaRoot, 'slow-pq-5s.mkv'));
    expect(File(libmpvPath).existsSync(), isTrue);
    expect(videoFile.existsSync(), isTrue);
    final video = videoFile.readAsBytesSync();
    const canary = 'vela-log-canary-7f3a1b2c9d';
    final headers = <String, String>{
      HttpHeaders.authorizationHeader: 'Bearer $canary',
      'X-Emby-Token': canary,
      HttpHeaders.cookieHeader: 'id=$canary',
    };
    final forms = <String>{
      canary,
      Uri.encodeComponent(canary),
      base64Encode(utf8.encode('user:$canary')),
    };
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      try {
        request.response.headers.contentType = ContentType(
          'video',
          'x-matroska',
        );
        request.response.add(video);
        await request.response.close();
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {}
      }
    });
    addTearDown(() => origin.close(force: true));
    final url = 'http://127.0.0.1:${origin.port}/movie.mkv';
    final dir = await _privateDir('canary');
    final logPath = p.join(dir.path, 'mpv.log');
    final backend = LibmpvPlanBPlayerBackend(
      surfaceHost: _Headless(),
      mpvLogFile: logPath,
    );
    final backendLogs = <String>[];
    final logSub = backend.logStream.listen(
      (entry) => backendLogs.add('${entry.prefix} ${entry.message}'),
    );
    String? openError;
    try {
      await backend.initialize(
        PlayerBackendConfig(
          libmpvPath: libmpvPath,
          vo: 'null',
          audioOutput: 'null',
          gpuApi: 'vulkan',
          hwdec: 'no',
          logLevel: BackendLogLevel.debug,
        ),
      );
      try {
        await backend
            .open(
              MediaOpenRequest(
                uri: url,
                headers: headers,
                autoPlay: false,
              ),
            )
            .timeout(const Duration(seconds: 12));
      } catch (error) {
        openError = error.runtimeType.toString();
      }
      expect(openError, isNull);
      await backend.stop();
    } finally {
      await logSub.cancel();
      try {
        await backend.dispose();
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    final logFile = File(logPath);
    final logText = logFile.existsSync() ? logFile.readAsStringSync() : '';
    final combined = '${backendLogs.join('\n')}\n$logText'
        '${backend.currentState.errorMessage ?? ''}'
        '${backend.displayDiagnostics}';
    final hits = forms.where((form) => combined.contains(form)).length;
    final facts = <String, Object?>{
      'case': 'protected_canary_log_isolation',
      'log_file_exists': logFile.existsSync(),
      'log_file_bytes': logFile.existsSync() ? logFile.lengthSync() : 0,
      'canary_hits': hits,
      'open_result': openError == null ? 'ok' : 'error',
    };
    stdout.writeln('LOG1_FACTS ${jsonEncode(facts)}');
    final logRoot = Platform.environment['LOG1_LOG_ROOT'];
    if (logRoot != null && logRoot.isNotEmpty) {
      Directory(logRoot).createSync(recursive: true);
      File(
        p.join(logRoot, 'canary_log_facts.json'),
      ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(facts));
    }
    expect(logFile.existsSync(), isTrue);
    expect(hits, 0);
  });
}
