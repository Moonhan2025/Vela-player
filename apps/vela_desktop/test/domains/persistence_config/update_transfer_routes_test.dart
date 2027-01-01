import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/update/update_route_sampling.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

import '../../loopback_download_client.dart';

final _bytes = Uint8List.fromList(
  List.generate(8 * 1024 * 1024, (i) => i % 251),
);
final _sha = sha256.convert(_bytes).toString();
const _name = 'Vela-Setup-fixture.exe';
final _base = Uri.https(
  'github.com',
  '/fixture/project/releases/download/fixture/',
);
final _asset = _base.resolve(_name);
final _routes = DownloadMirrorRouter.buildCandidateUris(
  _asset,
  DownloadSourcePreferences.defaults,
);

class _Fixture extends ReleaseUpdateChecker {
  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async =>
      VelaReleaseInfo(
        tagName: 'v1.0.0-rc.1',
        version: SemanticVersion.tryParse('v1.0.0-rc.1')!,
        htmlUrl: 'https://github.com/fixture/project/releases/tag/fixture',
        installer: VelaReleaseAsset(_name, _asset, _bytes.length, sha256: _sha),
        checksums: VelaReleaseAsset(
          'SHA256SUMS.txt',
          _base.resolve('SHA256SUMS.txt'),
          100,
        ),
        isPrerelease: true,
      );
}

class _Local extends HttpOverrides {}

class _Mapping extends HttpOverrides {
  _Mapping(this.server);
  final HttpServer server;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return HttpOverrides.runWithHttpOverrides(() => _Socket(server), _Local());
  }
}

class _Socket extends LoopbackDownloadClient {
  _Socket(HttpServer server) : super(server, (_) {});
  @override
  set idleTimeout(Duration value) {}
  @override
  set maxConnectionsPerHost(int? value) {}
  @override
  set autoUncompress(bool value) {}
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final request = await super.getUrl(url);
    request.headers.set(
      'x-test-lane',
      _routes.indexWhere((r) => r.host == url.host),
    );
    return request;
  }
}

void main() {
  test('repeat probes keep progress, restart drops bytes and stale speed', () {
    const running = UpdateProgressSnapshot(
      phase: UpdatePhase.downloading,
      downloadStep: UpdateDownloadStep.transfer,
      receivedBytes: 4096,
      bytesPerSecond: 1024,
    );
    final sampling = projectUpdateRoute(
      running,
      const DownloadRouteNotice(
        index: 0,
        count: 3,
        offset: 2048,
        reason: DownloadRouteReason.sampling,
      ),
    );
    expect(sampling.receivedBytes, 4096);
    expect(sampling.bytesPerSecond, 1024);
    expect(sampling.downloadStep, UpdateDownloadStep.transfer);
    final switched = projectUpdateRoute(
      sampling,
      const DownloadRouteNotice(
        index: 1,
        count: 3,
        offset: 4096,
        reason: DownloadRouteReason.slow,
      ),
    );
    expect(switched.receivedBytes, 4096);
    expect(switched.bytesPerSecond, isNull);
    final restart = projectUpdateRoute(
      switched,
      const DownloadRouteNotice(
        index: 1,
        count: 3,
        offset: 0,
        reason: DownloadRouteReason.restart,
      ),
    );
    expect(restart.receivedBytes, 0);
    expect(restart.bytesPerSecond, isNull);
    expect(restart.source, isNull);
    expect(restart.route!.reason, DownloadRouteReason.restart);
  });

  for (final mode in ['direct', 'manual', 'pause', 'cancel']) {
    test('live update route $mode', () async {
      final root = await Directory.systemTemp.createTemp('route-live-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final app = await Directory(p.join(root.path, 'app')).create();
      await File(p.join(app.path, 'uninstall.exe')).writeAsString('fixture');
      final executable = await File(p.join(app.path, 'vela_desktop.exe'))
          .writeAsString('not executable');
      final sources = DownloadSourcePreferences(
        mode: mode == 'direct'
            ? DownloadSourceMode.officialDirect
            : DownloadSourceMode.autoMirror,
      );
      final settings = AppSettingsStore(persistToDisk: false);
      final checker = _Fixture();
      final controller = VelaSelfUpdateController(
        checker: checker,
        settings: settings,
        windows: WindowsUpdateHandoff(
          dataRoot: p.join(root.path, 'data'),
          executablePath: executable.path,
          readInstallLocations: () async => [app.path],
        ),
        proxyResolver: WindowsProxyResolver(
          environment: {},
          isWindowsOverride: false,
        ),
      );
      final history = <UpdateProgressSnapshot>[];
      bool Function(int)? stale;
      UpdateProgressSnapshot? waiting;
      bool? selected;
      final writes = <int>[], probes = <int>[], offsets = <int>[];
      controller.progress.addListener(() {
        final state = controller.progress.value;
        history.add(state);
        if (mode == 'direct' ||
            stale != null ||
            state.receivedBytes <= 0 ||
            state.receivedBytes >= _bytes.length ||
            state.phase != UpdatePhase.downloading) {
          return;
        }
        final select = state.route?.select;
        if (select == null) return;
        stale = select;
        if (mode == 'manual') {
          selected = select(2);
        } else if (mode == 'pause') {
          controller.pause();
        } else {
          controller.cancel();
        }
      });
      addTearDown(() async {
        controller.dispose();
        checker.close();
        await server.close(force: true);
        await root.delete(recursive: true);
      });
      // LIFO: finish the controller-owned delete before removing its parent.
      addTearDown(() async {
        if (controller.progress.value.phase != UpdatePhase.readyToApply) return;
        final updates = Directory(p.join(root.path, 'data', 'updates'));
        final work = updates.listSync().whereType<Directory>()
            .singleWhere((d) => p.basename(d.path).startsWith('work-'));
        await controller.setChannel(settings.updateChannel);
        expect(controller.progress.value.phase, UpdatePhase.idle);
        expect(work.existsSync(), isFalse);
      });
      server.listen((request) async {
        final out = request.response;
        final lane = int.parse(request.headers.value('x-test-lane')!);
        final range = request.headers.value('range');
        if (request.uri.path.endsWith('SHA256SUMS.txt')) {
          out.add(utf8.encode('$_sha  $_name'));
        } else if (range == 'bytes=0-131071') {
          probes.add(lane);
          out.statusCode = 206;
          out.headers.set('content-range', 'bytes 0-131071/${_bytes.length}');
          out.contentLength = 131072;
          out.add(Uint8List.sublistView(_bytes, 0, 131072));
        } else {
          writes.add(lane);
          out.headers.set('etag', '"fixture"');
          out.headers.set('accept-ranges', 'bytes');
          var start = 0;
          if (range != null) {
            start = int.parse(range.substring(6).split('-').first);
            await Future<void>.delayed(const Duration(milliseconds: 80));
            waiting = controller.progress.value;
            out.statusCode = 206;
            out.headers.set(
              'content-range',
              'bytes $start-${_bytes.length - 1}/${_bytes.length}',
            );
          }
          offsets.add(start);
          out.contentLength = _bytes.length - start;
          out.add(Uint8List.sublistView(_bytes, start));
        }
        await out.close();
      });
      await HttpOverrides.runWithHttpOverrides(() async {
        await controller.check();
        await controller.setDownloadSource(sources);
        await controller.download();
      }, _Mapping(server));
      final result = controller.progress.value;
      final mid = history.firstWhere(
        (s) =>
            s.phase == UpdatePhase.downloading &&
            s.receivedBytes > 0 &&
            s.receivedBytes < _bytes.length,
      );
      expect(mid.actualSha256, isNull);
      expect(mid.source, isNull);
      expect(mid.route, isNotNull, reason: 'Need a route during transfer');
      expect(mid.downloadStep, UpdateDownloadStep.transfer);
      expect(result.route, isNull);
      for (final state in history.where(
        (s) => s.phase != UpdatePhase.downloading,
      )) {
        expect(state.route, isNull);
      }
      if (mode == 'direct') {
        expect(writes, [2]);
        expect(probes, isEmpty);
        expect(mid.route!.index, 0);
        expect(mid.route!.count, 1);
        expect(mid.route!.select, isNull);
      } else {
        expect(probes, unorderedEquals([0, 1]));
        expect(mid.route!.index, writes.first);
        expect(mid.route!.count, 3);
        expect(mid.route!.index, isNot(2));
        expect(mid.route!.select, isNotNull);
        expect(stale, isNotNull);
        expect(stale!(1), isFalse);
        expect(stale!(0), isFalse);
        expect(controller.progress.value, same(result));
        if (mode != 'manual') {
          expect(writes, hasLength(1));
          expect(result.actualSha256, isNull);
          expect(result.source, isNull);
          if (mode == 'pause') {
            expect(result.phase, UpdatePhase.paused);
            expect(result.receivedBytes, greaterThan(0));
          } else {
            expect(result.errorCode, 'cancelled');
          }
          return;
        }
        expect(selected, isTrue);
        expect(writes, [mid.route!.index, 2]);
        expect(offsets.last, greaterThan(0));
        expect(waiting!.route!.index, 2);
        expect(waiting!.route!.reason.name, 'connecting');
        expect(waiting!.route!.select, isNull);
        expect(waiting!.source, isNull);
        expect(waiting!.bytesPerSecond, isNull);
        final change = history.firstWhere(
          (s) =>
              s.route?.reason == DownloadRouteReason.manual &&
              s.route?.index == 2,
        );
        expect(change.receivedBytes, offsets.last);
        expect(change.bytesPerSecond, isNull);
        expect(change.source, isNull);
      }
      expect(
        result.phase,
        UpdatePhase.readyToApply,
        reason: result.errorMessage,
      );
      expect(result.actualSha256, _sha);
      expect(result.source, DownloadHitSource.officialDirect);
      expect(result.receivedBytes, _bytes.length);
    });
  }
}
