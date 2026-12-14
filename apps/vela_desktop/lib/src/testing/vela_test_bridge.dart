import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../media/local_file_media_source_provider.dart';

export '../app/vela_player_controller.dart' show kVelaTestBridgeEnabled;

typedef _Json = Map<String, Object?>;

final class VelaTestBridge {
  VelaTestBridge(this.controller);

  final VelaPlayerController controller;
  HttpServer? _server;
  Future<void>? _starting;
  bool _closed = false;
  bool _acting = false;

  InternetAddress? get address => _server?.address;

  Future<void> start([Map<String, String>? environment]) async {
    if (!kVelaTestBridgeEnabled || _closed) return;
    controller.attachQaShutdown(close);
    await (_starting ??= _bind(environment ?? Platform.environment));
  }

  Future<void> _bind(Map<String, String> env) async {
    final token = env['VELA_TEST_BRIDGE_TOKEN'];
    final port = int.tryParse(env['VELA_TEST_BRIDGE_PORT'] ?? '', radix: 10);
    if (token == null || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(token) ||
        port == null || port < 1 || port > 65535) {
      return;
    }
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      _server = server;
      server.idleTimeout = const Duration(seconds: 5);
      server.listen((request) => unawaited(
        _handle(request, 'Bearer $token').catchError((Object _) {
          // The client may disconnect while a command is running.
        })),
          onError: (Object _) {});
    } on SocketException {
      // A lost port race must never take down playback or bind a fallback.
    }
  }

  Future<void> close() async {
    _closed = true;
    await _starting;
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest request, String expected) async {
    final response = request.response;
    response.persistentConnection = false;
    response.headers.contentType = ContentType.json;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    void send(int status, _Json data) {
      final body = jsonEncode(data);
      response.statusCode = status;
      response.write(body);
    }

    try {
      final auth = request.headers[HttpHeaders.authorizationHeader];
      if (auth == null || auth.length != 1 || auth.single != expected) {
        send(401, {'error': 'unauthorized'});
      } else if (request.method == 'GET' && request.uri.path == '/state') {
        send(200, await _snapshot());
      } else if (request.method == 'POST' && request.uri.path == '/action') {
        final bytes = <int>[];
        await for (final chunk in request.timeout(const Duration(seconds: 3))) {
          if (bytes.length + chunk.length > 8192) throw const FormatException();
          bytes.addAll(chunk);
        }
        final data = jsonDecode(utf8.decode(bytes));
        if (data is! _Json || data['action'] is! String) throw const FormatException();
        if (_closed || _acting) {
          send(409, {'error': 'busy'});
        } else {
          _acting = true;
          try {
            final result = await _action(data);
            if (result == null) {
              send(404, {'error': 'unknown_action'});
            } else {
              send(200, result);
            }
          } finally {
            _acting = false;
          }
        }
      } else {
        send(404, {'error': 'not_found'});
      }
    } on FormatException {
      send(400, {'error': 'invalid_arguments'});
    } on TimeoutException {
      send(408, {'error': 'timeout'});
    } catch (_) {
      send(500, {'error': 'operation_failed'});
    } finally {
      await response.close().catchError((Object _) {});
    }
  }

  // Only project bounded primitives. Never serialize a model, URI, error,
  // diagnostics string, filter chain or runtime configuration wholesale.
  Future<_Json> _snapshot([PlaybackTelemetry? sample]) async {
    final c = controller;
    final host = c.playerBackend.surfaceHost;
    final rect = await host.getWindowBounds();
    final hdr = host is DisplayColorHost ? await host.queryHdrEnabled() : null;
    final w = c.windowState;
    final state = c.playbackState;
    final t = sample ?? c.telemetry;
    final timing = c.library?.timing.snapshot();
    final peak = RegExp(r'\btarget-peak=(auto|[0-9]+)(?: |$)')
        .firstMatch(c.displayDiagnostics)?.group(1);
    String? driver(String current, String fallback) {
      final name = current.isEmpty ? fallback : current;
      const drivers = {
        'gpu-next', 'gpu', 'null', 'auto', 'no', 'nvdec', 'nvdec-copy',
        'd3d11va', 'd3d11va-copy', 'dxva2', 'dxva2-copy', 'vulkan',
        'vulkan-copy', 'vaapi', 'videotoolbox', 'cuda', 'cuda-copy',
      };
      return drivers.contains(name) ? name : null;
    }

    return {
      'route': c.mediaVisible ? 'player' : timing != null && timing.gateReadyMs == null
          ? 'startup' : 'home',
      'mediaVisible': c.mediaVisible,
      'initialized': c.initialized,
      'busy': c.busy,
      'window': {'rect': rect?.toJson(), 'fullscreen': w.isFullscreen, 'pip': w.isPip},
      'display': {'hdr': hdr, 'mode': hdr == null ? 'unknown' : hdr ? 'HDR' : 'SDR'},
      'playback': {
        'generation': c.qaPlaybackGeneration,
        'positionMs': state.position.inMilliseconds,
        'durationMs': state.duration.inMilliseconds,
        'paused': state.status == PlaybackStatus.paused,
        'status': state.status.name,
        'rate': state.rate,
      },
      'mpv': {
        'vo': driver(t.currentVo, t.vo),
        'hwdec': driver(t.hwdecCurrent, t.hwdec),
        'fps': t.estimatedVfFps,
        'frameDropCount': t.frameDropCount,
        'decoderFrameDropCount': t.decoderFrameDropCount,
        'targetPeak': peak,
      },
      'quality': {
        'slot': c.activeSlot,
        'filterFailed': c.enhancementCoordinator.filterFailedNotifier.value,
        'busy': c.enhancementCoordinator.busy,
      },
      'danmaku': {
        'visible': c.danmakuVisible,
        'sources': c.danmakuSources.length,
        'sidecarError': c.danmakuSidecarError.isNotEmpty,
      },
      'library': {
        'sqliteReady': timing?.sqliteOpenMs != null && timing?.libraryFailure == null,
        'historyReady': timing?.historyReadyMs != null,
        'failed': timing?.libraryFailure != null,
        'metadataRevision': c.displayInfoCoordinator.homeMetadataRevision,
      },
    };
  }

  Future<_Json?> _action(_Json data) async {
    final c = controller;
    const fields = {
      'open_media': {'path'},
      'close_media': <String>{},
      'play_pause': <String>{},
      'seek_ms': {'ms'},
      'set_quality_slot': {'slot'},
      'set_rate': {'rate'},
      'toggle_fullscreen': <String>{},
      'poll_telemetry': <String>{},
      'wait_until': {'field', 'equals', 'timeoutMs'},
    };
    final allowed = fields[data['action']];
    if (allowed == null) return null;
    if (data.keys.any((key) => key != 'action' && !allowed.contains(key))) {
      throw const FormatException();
    }
    switch (data['action']) {
      case 'open_media':
        final path = data['path'];
        if (path is! String || !p.isAbsolute(path) || path.contains('\x00') ||
            path.startsWith(r'\\') || path.startsWith('//') ||
            !LocalFileMediaSourceProvider.isSupportedVideoPath(path) ||
            !await File(path).exists()) {
          throw const FormatException();
        }
        if (_closed) throw StateError('closed');
        await c.handleDroppedPaths([path]);
      case 'close_media':
        await c.closeCurrentMedia();
      case 'play_pause':
        await c.togglePlayPause();
      case 'seek_ms':
        final ms = data['ms'];
        if (ms is! int || ms < 0 || ms > 9007199254740991) throw const FormatException();
        await c.seekTo(Duration(milliseconds: ms), exact: true);
      case 'set_quality_slot':
        final slot = data['slot'];
        if (slot is! int || !c.qualitySlots.any((s) => s.slotIndex == slot)) {
          throw const FormatException();
        }
        await c.switchQualitySlot(slot);
      case 'set_rate':
        final rate = data['rate'];
        if (rate is! num || rate < 0.25 || rate > 4) throw const FormatException();
        await c.setRate(rate.toDouble());
      case 'toggle_fullscreen':
        await c.toggleFullscreen();
      case 'poll_telemetry':
        final backend = c.playerBackend;
        if (backend is PlaybackTelemetryControl) return _snapshot(await backend.pollTelemetry());
      case 'wait_until':
        final field = data['field'];
        final ms = data['timeoutMs'] ?? 5000;
        if (field is! String || ms is! int || ms < 1 || ms > 30000) {
          throw const FormatException();
        }
        final expected = data['equals'];
        if (expected is! bool && expected is! num && expected is! String) {
          throw const FormatException();
        }
        final clock = Stopwatch()..start();
        while (!_closed) {
          final snapshot = await _snapshot();
          Object? value = snapshot;
          for (final key in field.split('.')) {
            if (value is! _Json || !value.containsKey(key)) throw const FormatException();
            value = value[key];
          }
          if (value == expected) return snapshot;
          if (clock.elapsedMilliseconds >= ms) throw TimeoutException('wait');
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        throw TimeoutException('closed');
      default:
        return null;
    }
    return _snapshot();
  }
}
