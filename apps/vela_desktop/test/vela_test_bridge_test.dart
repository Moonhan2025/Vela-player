import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/testing/vela_test_bridge.dart';

import 'control_center_ui_test.dart' show ControlCenterFakePlayerBackend;
import 'shell_osd_v091_wiring_test.dart' show buildOpenController;

const secret = 'private-fixture';
final token = 'ab' * 32;

class _Loopback extends HttpOverrides {}

class _Probe extends ControlCenterFakePlayerBackend implements PlaybackTelemetryControl {
  @override
  void setTelemetryObserved(bool observed) {}

  @override
  Future<PlaybackTelemetry> pollTelemetry() async => const PlaybackTelemetry(
    vo: 'gpu-next',
    hwdec: 'nvdec',
    vf: 'DPAPI $secret Authorization: Bearer $secret',
    estimatedVfFps: 48,
  );

  @override
  Future<void> togglePlayPause() async {
    throw StateError('proxy://user:$secret@host/?key=$secret');
  }

  Duration? sought;
  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    sought = position;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('compile gate, loopback, authentication, projection, actions, release', () async {
    final backend = _Probe();
    final controller = buildOpenController(backend);
    addTearDown(controller.dispose);
    final bridge = VelaTestBridge(controller);
    addTearDown(bridge.close);
    final ip = InternetAddress.loopbackIPv4;
    final socket = await ServerSocket.bind(ip, 0);
    final port = socket.port;
    await socket.close();
    final env = {'VELA_TEST_BRIDGE_PORT': '$port', 'VELA_TEST_BRIDGE_TOKEN': token};
    await bridge.start(env);
    if (!kVelaTestBridgeEnabled) {
      expect(bridge.address, isNull);
      await (await ServerSocket.bind(ip, port)).close();
      return;
    }
    expect(bridge.address?.address, '127.0.0.1');
    await controller.initialize();
    await backend.open(const MediaOpenRequest(
      uri: 'https://user:$secret@host/media?token=$secret',
      headers: {'Authorization': 'Bearer $secret'},
    ));
    await Future<void>.delayed(Duration.zero);
    final client = _Loopback().createHttpClient(null)..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    Future<Map<String, dynamic>> send(int code, {
      String? auth, Object? data, String? raw,
    }) async {
      final action = data != null || raw != null;
      final uri = Uri.http('127.0.0.1:$port', action ? '/action' : '/state');
      final request = await client.openUrl(action ? 'POST' : 'GET', uri);
      if (auth != null) request.headers.set('Authorization', 'Bearer $auth');
      if (action) request.write(raw ?? jsonEncode(data));
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      expect(response.statusCode, code, reason: text);
      for (final bad in [secret, token, 'DPAPI', 'Authorization', 'Bearer', 'proxy',
        '://', 'token=', 'currentUri', 'Users', 'headers', Platform.resolvedExecutable]) {
        expect(text, isNot(contains(bad)));
      }
      return jsonDecode(text) as Map<String, dynamic>;
    }

    await send(401);
    await send(401, auth: 'wrong', data: {'action': 'play_pause'});
    final state = await send(200, auth: token);
    expect(state.keys, containsAll(['route', 'mediaVisible', 'window', 'display',
      'playback', 'mpv', 'quality', 'danmaku', 'library', 'workspace', 'sourcePlayback']));
    expect(state['mpv'].keys, containsAll(['vo', 'hwdec', 'fps', 'frameDropCount',
      'decoderFrameDropCount', 'targetPeak']));
    expect(state['workspace'].keys, containsAll([
      'activeTab', 'homeLayoutMode', 'minimalHideTopBar', 'seriesDrawerOpen',
      'endpointCount', 'remoteEndpointCount', 'seriesCount', 'scanning',
    ]));
    expect(state['sourcePlayback'].keys, containsAll([
      'hasActiveSession', 'protocol', 'candidateCount',
      'failedSourceCount', 'watchedMs', 'eligible',
    ]));
    expect(state['library']['historyReady'], false);
    final polled = await send(200, auth: token, data: {'action': 'poll_telemetry'});
    expect(polled['mpv']['fps'], 48);
    await send(200, auth: token, data: {'action': 'seek_ms', 'ms': 123});
    expect(backend.sought?.inMilliseconds, 123);
    await send(200, auth: token, data: {'action': 'set_rate', 'rate': 1.25});
    await send(200, auth: token, data: {'action': 'toggle_fullscreen'});
    await send(200, auth: token, data: {'action': 'set_quality_slot', 'slot': 0});
    final dir = await Directory.systemTemp.createTemp('vela-bridge-');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/$secret.mkv').create();
    final opened = await send(200, auth: token, data: {'action': 'open_media', 'path': file.path});
    expect(opened['playback']['generation'], 1);
    expect(controller.currentItem, isNotNull);
    final closed = await send(200, auth: token, data: {'action': 'close_media'});
    expect(closed['playback']['generation'], 2);
    expect(controller.currentItem, isNull);
    await send(200, auth: token, data: {
      'action': 'wait_until', 'field': 'library.historyReady', 'equals': false,
    });
    await send(408, auth: token, data: {
      'action': 'wait_until', 'field': 'library.historyReady', 'equals': true, 'timeoutMs': 1,
    });
    await send(500, auth: token, data: {'action': 'play_pause'});
    await send(404, auth: token, data: {'action': secret});
    await send(400, auth: token, raw: '{');
    for (final input in [
      {'action': 'seek_ms', 'ms': -1},
      {'action': 'set_quality_slot', 'slot': -123},
      {'action': 'set_rate', 'rate': 0},
      {'action': 'open_media', 'path': 'https://host/?key=$secret'},
      {'action': 'wait_until', 'field': 'bad', 'equals': true},
      {'action': 'seek_ms', 'ms': 2, 'headers': secret},
    ]) {
      await send(400, auth: token, data: input);
    }
    await bridge.close();
    await (await ServerSocket.bind(ip, port)).close();
  });

  test('production QA drain releases the socket and preserves late cover jobs', () async {
    final ip = InternetAddress.loopbackIPv4;
    final socket = await ServerSocket.bind(ip, 0);
    final port = socket.port;
    await socket.close();
    final controller = buildOpenController(_Probe());
    addTearDown(controller.dispose);
    final bridge = VelaTestBridge(controller);
    addTearDown(bridge.close);
    await bridge.start({'VELA_TEST_BRIDGE_PORT': '$port', 'VELA_TEST_BRIDGE_TOKEN': token});
    var drained = false;
    controller.drainHomeCoverJobsBeforeShutdown = () async { drained = true; };
    await controller.closeWindow();
    expect(bridge.address, isNull);
    expect(drained, isTrue);
    await (await ServerSocket.bind(ip, port)).close();
  });

  test('missing or malformed environment and shutdown during bind', () async {
    final controller = buildOpenController(_Probe());
    addTearDown(controller.dispose);
    final ip = InternetAddress.loopbackIPv4;
    final socket = await ServerSocket.bind(ip, 0);
    final port = socket.port;
    await socket.close();
    for (final env in [
      {'VELA_TEST_BRIDGE_TOKEN': token},
      {'VELA_TEST_BRIDGE_PORT': '$port'},
      {'VELA_TEST_BRIDGE_PORT': '$port', 'VELA_TEST_BRIDGE_TOKEN': 'bad'},
    ]) {
      final bridge = VelaTestBridge(controller);
      await bridge.start(env);
      expect(bridge.address, isNull);
      await bridge.close();
    }
    final bridge = VelaTestBridge(controller);
    final pending = bridge.start({'VELA_TEST_BRIDGE_PORT': '$port', 'VELA_TEST_BRIDGE_TOKEN': token});
    await bridge.close();
    await pending;
    await (await ServerSocket.bind(ip, port)).close();
  });

  test('workspace and sourcePlayback snapshot project bounded primitives with zero secret leakage', () async {
    final dir = await Directory.systemTemp.createTemp('vela-bridge-ws-');
    addTearDown(() => dir.delete(recursive: true));
    final appearance = AppearanceStore(directory: dir);
    addTearDown(appearance.dispose);
    await appearance.setHomeLayoutMode(HomeLayoutMode.cinemaFocus);
    await appearance.setMinimalHideTopBar(true);

    final wsState = ValueNotifier<WorkspaceBridgeState>(
      const WorkspaceBridgeState(
        activeTab: 'library',
        seriesDrawerOpen: true,
        endpointCount: 3,
        remoteEndpointCount: 2,
        seriesCount: 14,
        scanning: true,
        endpointProtocols: {'ep-secret-id': MediaSourceProtocol.emby},
      ),
    );
    addTearDown(wsState.dispose);

    final controller = buildOpenController(_Probe());
    addTearDown(controller.dispose);
    final bridge = VelaTestBridge(
      controller,
      appearanceStore: appearance,
      workspaceState: wsState,
    );
    addTearDown(bridge.close);

    final ip = InternetAddress.loopbackIPv4;
    final socket = await ServerSocket.bind(ip, 0);
    final port = socket.port;
    await socket.close();
    await bridge.start({'VELA_TEST_BRIDGE_PORT': '$port', 'VELA_TEST_BRIDGE_TOKEN': token});
    if (!kVelaTestBridgeEnabled) return;

    final client = _Loopback().createHttpClient(null)..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    final req = await client.openUrl('GET', Uri.http('127.0.0.1:$port', '/state'));
    req.headers.set('Authorization', 'Bearer $token');
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    expect(res.statusCode, 200);
    expect(body, isNot(contains('ep-secret-id')));
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    expect(decoded['workspace'], {
      'activeTab': 'library',
      'homeLayoutMode': 'cinemaFocus',
      'minimalHideTopBar': true,
      'seriesDrawerOpen': true,
      'endpointCount': 3,
      'remoteEndpointCount': 2,
      'seriesCount': 14,
      'scanning': true,
    });
    expect(decoded['sourcePlayback'], {
      'hasActiveSession': false,
      'protocol': null,
      'candidateCount': 0,
      'failedSourceCount': 0,
      'watchedMs': 0,
      'eligible': false,
    });
  });
}
