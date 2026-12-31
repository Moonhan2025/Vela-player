import 'dart:async';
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
import 'package:vela_desktop/src/update/installer_update_state.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

import '../../loopback_download_client.dart';

final _bytes = Uint8List.fromList(
  List.generate(8 * 1024 * 1024, (i) => i % 251),
);
final _sha = sha256.convert(_bytes).toString();
final _small = Uint8List.sublistView(_bytes, 0, 1024);
final _smallSha = sha256.convert(_small).toString();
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
  _Fixture(this.signed, {this.small = false});
  final bool small;
  final bool signed;
  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async =>
      VelaReleaseInfo(
        tagName: 'v1.0.0-rc.1',
        version: SemanticVersion.tryParse('v1.0.0-rc.1')!,
        htmlUrl: 'https://github.com/fixture/project/releases/tag/fixture',
        installer: VelaReleaseAsset(
          _name,
          signed ? _asset.replace(query: 'sample=1') : _asset,
          small ? _small.length : _bytes.length,
          sha256: small ? _smallSha : _sha,
        ),
        checksums: VelaReleaseAsset(
          'SHA256SUMS.txt',
          _base.resolve('SHA256SUMS.txt'),
          100,
        ),
        isPrerelease: true,
      );
}

// Only the final Windows handoff is inert. A real downloader and cache are used.
class _Recovery extends WindowsUpdateHandoff {
  _Recovery(String root) : super(dataRoot: root);
  bool prepared = false;
  String? preparedWork;
  @override
  bool get processElevated => false;
  @override
  Future<UpdateInstallMode> detectMode() async => UpdateInstallMode.installer;
  @override
  Future<WindowsUpdatePlan> prepare({
    required UpdateInstallMode mode,
    required Directory work,
    required String payloadPath,
    required String expectedSha256,
    bool elevated = false,
  }) async {
    expect(elevated, isTrue);
    expect(expectedSha256, _sha);
    preparedWork = work.path;
    prepared = true;
    return (installer: true, script: '', path: '', approval: null);
  }
  @override
  Future<Process> start(WindowsUpdatePlan plan, {
    ProcessStartMode mode = ProcessStartMode.detached,
  }) async => fail('No installation authority');
}

class _Local extends HttpOverrides {}

class _Mapping extends HttpOverrides {
  _Mapping(this.server);
  final HttpServer server;
  final sockets = <_Socket>[];
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = HttpOverrides.runWithHttpOverrides(() => _Socket(server), _Local());
    sockets.add(client);
    return client;
  }
}

class _Socket extends LoopbackDownloadClient {
  _Socket(HttpServer server) : super(server, (_) {});
  bool interrupted = false;
  @override
  void close({bool force = false}) {
    interrupted |= force;
    super.close(force: force);
  }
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
  for (final mode in [
    'live-manifest',
    'live-sampling',
    'small-skip',
    'pause-probe',
    'dispose-probe',
    'import',
    'recovery',
    'pause-manifest',
    'pause-sampling',
    'pause-transfer',
    'pause-cancel',
    'pause-retire',
    'pause-wrong',
    'pause-channel',
    'cache-order',
    'part-order',
    'busy-lock',
    'fast-second',
    'fast-first',
    'instant-primary',
    'burst-primary',
    'invalid-first',
    '416-first',
    'wrong-206',
    'redirect',
    'total',
    'all-slow',
    'digest',
    'ignored',
    '416',
    'cancel',
    'direct',
    'custom',
    'signed',
  ]) {
    test('controller cold verified fixture $mode', () async {
      final root = await Directory.systemTemp.createTemp('origin-check-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final app = await Directory(p.join(root.path, 'app')).create();
      await File(p.join(app.path, 'uninstall.exe')).writeAsString('fixture');
      final executable = await File(p.join(app.path, 'vela_desktop.exe'))
          .writeAsString('not executable');
      final sources = DownloadSourcePreferences(
        mode: mode == 'direct'
            ? DownloadSourceMode.officialDirect
            : DownloadSourceMode.autoMirror,
        customMirrorPrefix: mode == 'custom'
            ? 'https://local.example.com/'
            : null,
      );
      final settings = AppSettingsStore(persistToDisk: false);
      final small = mode == 'small-skip';
      final checker = _Fixture(mode == 'signed', small: small);
      final live = mode.startsWith('live-');
      final manifestGate = mode == 'live-manifest';
      final entered = Completer<void>(), release = Completer<void>();
      final fresh = Completer<void>(), finish = Completer<void>();
      final drained = Completer<void>();
      final held = <int>[], released = <int>[];
      final expectedHeld = manifestGate ? 1 : 2;
      final recovery = _Recovery(p.join(root.path, 'data'));
      var disposed = false;
      final controller = VelaSelfUpdateController(
        checker: checker,
        settings: settings,
        windows: mode == 'recovery' ? recovery : WindowsUpdateHandoff(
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
      final cache = Directory(p.join(root.path, 'data', 'updates', 'downloads', _sha));
      var manifests = 0;
      var didPause = false;
      controller.progress.addListener(() {
        final state = controller.progress.value;
        history.add(state);
        final step = state.downloadStep?.name;
        if (mode == 'recovery' || mode == 'import' || state.phase == UpdatePhase.verifying) {
          expect(controller.canPause, isFalse);
          controller.pause();
          return;
        }
        if (didPause || !mode.startsWith('pause-') || mode == 'pause-probe') return;
        if ((mode == 'pause-manifest' && step == 'manifest') ||
            (mode == 'pause-sampling' && step == 'sampling') ||
            (mode != 'pause-sampling' && mode != 'pause-manifest' &&
                step == 'transfer' && state.receivedBytes > 0)) {
          didPause = true;
          controller.pause();
          controller.pause();
          if (mode == 'pause-cancel') controller.cancel();
        }
      });
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        if (!finish.isCompleted) finish.complete();
        if (recovery.preparedWork case final String work) {
          expect(Directory(work).existsSync(), isFalse, reason: 'release recovery workspace before disposal');
        }
        if (!disposed) controller.dispose();
        checker.close();
        await server.close(force: true);
        await root.delete(recursive: true);
      });
      // LIFO: finish the controller-owned delete before removing its parent.
      addTearDown(() async {
        if (disposed) return;
        final state = controller.progress.value;
        // Recovery retains the newly verified package for a separate confirmation click.
        final retained = mode == 'recovery' && state.errorCode == 'installPermissionDenied';
        if (state.phase != UpdatePhase.readyToApply && !retained) return;
        final updates = Directory(p.join(root.path, 'data', 'updates'));
        final work = updates.listSync().whereType<Directory>()
            .singleWhere((d) => p.basename(d.path).startsWith('work-') &&
                (!retained || d.path == recovery.preparedWork));
        await controller.setChannel(settings.updateChannel);
        expect(controller.progress.value.phase, UpdatePhase.idle);
        expect(work.existsSync(), isFalse);
      });
      final probes = <int>[], writes = <int>[];
      final progress = <int>[];
      controller.progress.addListener(
        () => progress.add(controller.progress.value.receivedBytes),
      );
      server.listen((request) async {
        final out = request.response;
        final lane = int.parse(request.headers.value('x-test-lane')!);
        final manifest = request.uri.path.endsWith('SHA256SUMS.txt');
        final range = request.headers.value('range');
        if (manifest) manifests++;
        if (live && (manifestGate ? manifest && manifests == 1 : range != null)) {
          if (!manifestGate) {
            expect(range, 'bytes=0-131071');
            probes.add(lane);
          }
          held.add(lane);
          if (held.length == expectedHeld) entered.complete();
          await release.future;
          try {
            if (manifestGate) {
              out.add(utf8.encode('$_sha  $_name'));
            } else {
              out.statusCode = 206;
              out.contentLength = 131072;
              out.headers.set('content-range', 'bytes 0-131071/${_bytes.length}');
              out.add(Uint8List.sublistView(_bytes, 0, 131072));
            }
            await out.close();
          } on IOException {
            // The paused request may already have closed its socket.
            expect(release.isCompleted, isTrue);
          } finally {
            released.add(lane);
            if (released.length == expectedHeld) drained.complete();
          }
          return;
        }
        if (manifest) {
          if (live && manifests == 2) {
            expect(lane, 2);
            fresh.complete();
            await finish.future;
          }
          out.add(utf8.encode('${small ? _smallSha : _sha}  $_name'));
          await out.close();
          return;
        }
        if (range == null) {
          writes.add(lane);
          if (small) {
            out.contentLength = _small.length;
            out.add(_small);
            await out.close();
            return;
          }
          out.contentLength = _bytes.length;
          if (mode.startsWith('pause-')) {
            try {
              out.add(Uint8List.sublistView(
                mode == 'pause-wrong' && didPause ? Uint8List(_bytes.length) : _bytes,
                0,
                1048576,
              ));
              await out.flush();
              await Future<void>.delayed(const Duration(milliseconds: 80));
              out.add(Uint8List.sublistView(_bytes, 1048576));
              await out.close();
            } on IOException {
              expect(didPause, isTrue);
            }
            return;
          }
          out.add(mode == 'digest' ? Uint8List(_bytes.length) : _bytes);
          await out.close();
          return;
        }
        if (mode.startsWith('pause-') && range != 'bytes=0-131071') {
          writes.add(lane);
          final offset = int.parse(range.substring(6, range.length - 1));
          final body = mode == 'pause-wrong' ? Uint8List(_bytes.length) : _bytes;
          out.statusCode = 206;
          out.headers.set('content-range', 'bytes $offset-${_bytes.length - 1}/${_bytes.length}');
          out.add(Uint8List.sublistView(body, offset));
          await out.close();
          return;
        }
        probes.add(lane);
        expect(range, 'bytes=0-131071');
        expect(request.headers.value('accept-encoding'), 'identity');
        expect(request.headers.value('authorization'), isNull);
        if (mode == 'pause-probe' || mode == 'dispose-probe') {
          if (mode == 'dispose-probe' && !disposed) {
            disposed = true;
            controller.dispose();
          } else if (mode == 'pause-probe' && !didPause) {
            didPause = true;
            controller.pause();
          }
          try {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            await out.close();
          } on IOException {
            expect(disposed || didPause, isTrue);
          }
          return;
        }
        if (mode == 'cancel') {
          controller.cancel();
          await out.close();
          return;
        }
        final slow = lane == (mode == 'fast-first' ? 1 : 0);
        if (mode == 'redirect' && !slow) {
          out.statusCode = 302;
          out.headers.set('location', '/rejected');
          await out.close();
          return;
        }
        if (!slow && const ['ignored', '416'].contains(mode)) {
          out.statusCode = mode == '416' ? 416 : 200;
          out.add([1, 2, 3]);
          await out.close();
          return;
        }
        if (mode == '416-first' && lane == 0) {
          out.statusCode = 416;
          await out.close();
          return;
        }
        const count = 131072;
        out.statusCode = 206;
        out.contentLength = count;
        out.bufferOutput = false;
        final wrong =
            mode == 'wrong-206' && !slow ||
            mode == 'invalid-first' && lane == 0;
        out.headers.set(
          'content-range',
          'bytes ${wrong ? 1 : 0}-131071/${_bytes.length + (mode == 'total' && !slow ? 1 : 0)}',
        );
        if (mode.endsWith('-primary') && lane == 0) {
          if (mode == 'burst-primary') {
            out.add(Uint8List.sublistView(_bytes, 0, 16384));
            await out.flush();
            await Future<void>.delayed(const Duration(milliseconds: 4));
            out.add(Uint8List.sublistView(_bytes, 16384, count));
          } else {
            out.add(Uint8List.sublistView(_bytes, 0, count));
          }
          await out.close();
          return;
        }
        if (!slow) await Future<void>.delayed(const Duration(milliseconds: 65));
        try {
          for (var i = 0; i < count; i += 16384) {
            out.add(Uint8List.sublistView(_bytes, i, i + 16384));
            await out.flush();
            await Future<void>.delayed(
              Duration(
                milliseconds: mode.endsWith('-primary')
                    ? 64
                    : slow || mode == 'all-slow'
                    ? 52
                    : 8,
              ),
            );
          }
          await out.close();
        } on IOException {
          // Expected when the owner closes the slower probe or rejects an invalid range.
          expect(writes.length, lessThanOrEqualTo(1));
        }
      });
      final mapping = _Mapping(server);
      await HttpOverrides.runWithHttpOverrides(() async {
        await controller.check();
        await controller.setDownloadSource(sources);
        if (live) {
          const limit = Duration(seconds: 5);
          final initial = controller.download();
          await entered.future.timeout(limit);
          expect(held.length, expectedHeld);
          if (!manifestGate) expect(probes, unorderedEquals([0, 1]));
          expect(controller.progress.value.downloadStep,
              manifestGate ? UpdateDownloadStep.manifest : UpdateDownloadStep.sampling);
          expect(controller.canPause, isTrue);
          expect(writes, isEmpty);
          final pending = mapping.sockets.where((s) => !s.interrupted).toList();
          expect(pending, hasLength(expectedHeld));
          controller.pause();
          await initial.timeout(limit);
          expect(pending.every((s) => s.interrupted), isTrue);
          expect(released, isEmpty);
          expect(controller.progress.value.phase, UpdatePhase.paused);
          expect(controller.progress.value.downloadStep, isNull);
          expect(controller.progress.value.bytesPerSecond, isNull);
          expect(manifests, 1);
          expect(writes, isEmpty);

          await controller.setDownloadSource(DownloadSourcePreferences(
            mode: DownloadSourceMode.officialDirect,
          ));
          final next = controller.resume();
          await fresh.future.timeout(limit);
          final waiting = controller.progress.value;
          expect(waiting.downloadStep, UpdateDownloadStep.manifest);
          final stamp = history.length;
          release.complete();
          await drained.future.timeout(limit);
          await Future<void>.delayed(Duration.zero);
          expect(released, unorderedEquals(held));
          expect(history.length, stamp);
          expect(controller.progress.value, same(waiting));
          expect(manifests, 2);
          expect(writes, isEmpty);
          expect(await File(p.join(cache.path, 'update.exe.part')).exists(), isFalse);
          finish.complete();
          await next.timeout(limit);
          expect(writes, [2]);
          expect(manifests, 2);
          expect(probes.length, manifestGate ? 0 : 2);
          expect(controller.progress.value.phase, UpdatePhase.readyToApply);
          expect(controller.progress.value.actualSha256, _sha);
          expect(controller.progress.value.source, DownloadHitSource.officialDirect);
          return;
        }
        if (small) {
          await controller.download();
          expect(controller.progress.value.actualSha256, _smallSha);
          expect(writes, hasLength(1));
          expect(probes, isEmpty);
          expect(history.where((s) => s.downloadStep == UpdateDownloadStep.sampling), isEmpty);
          return;
        }
        if (mode == 'dispose-probe') {
          await controller.download();
          expect(disposed, isTrue);
          expect(writes, isEmpty);
          expect(history.last.downloadStep, UpdateDownloadStep.sampling);
          return;
        }
        if (mode == 'import') {
          final input = await File(p.join(root.path, _name)).writeAsBytes(_bytes);
          await File(p.join(root.path, 'SHA256SUMS.txt')).writeAsString('$_sha  $_name');
          await controller.importPackage(input.path);
          expect(controller.progress.value.phase, UpdatePhase.readyToApply);
          expect(controller.progress.value.origin, UpdatePackageOrigin.localImport);
          expect(manifests, 0);
          expect(writes, isEmpty);
          return;
        }
        if (mode == 'recovery') {
          final work = await (await recovery.openWorkspaceRoot()).createTemp('work-');
          await InstallerUpdateState(recovery.updates).begin(work);
          await File(p.join(work.path, 'update.exe')).writeAsString('inert');
          await File(p.join(work.path, 'installer.result')).writeAsString('20');
          final failure = await controller.readInstallerFailure();
          expect(failure?.permissionDenied, isTrue);
          await controller.recoverInstallation(failure!);
          expect(recovery.prepared, isTrue);
          expect(writes, hasLength(1));
          expect(controller.progress.value.errorCode, 'installPermissionDenied');
          expect(history.any((s) => s.phase == UpdatePhase.paused), isFalse);
          return;
        }
        if (mode == 'busy-lock' || mode.endsWith('-order')) {
          await cache.create(recursive: true);
          if (mode == 'busy-lock') {
            final lock = await File(p.join(cache.path, 'download.lock')).open(mode: FileMode.append);
            await lock.lock();
            try {
              await controller.download();
              expect(controller.progress.value.phase, UpdatePhase.failed);
              expect(writes, isEmpty);
            } finally {
              await lock.close();
            }
            await controller.download();
            expect(controller.progress.value.phase, UpdatePhase.readyToApply);
            return;
          }
          await File(p.join(cache.path, mode == 'part-order' ? 'update.exe.part' : 'update.exe'))
              .writeAsBytes(_bytes);
          await controller.download();
          expect(controller.progress.value.phase, UpdatePhase.readyToApply);
          expect(controller.progress.value.source, DownloadHitSource.cache);
          expect(controller.progress.value.receivedBytes, _bytes.length);
          expect(writes, isEmpty);
          final afterVerify = history.skipWhile((s) => s.phase != UpdatePhase.verifying);
          expect(afterVerify, isNotEmpty);
          expect(afterVerify.any((s) => s.phase == UpdatePhase.downloading), isFalse);
          expect(afterVerify.every((s) => s.downloadStep == null), isTrue);
          expect(probes, isEmpty);
          expect(history.where((s) => s.downloadStep == UpdateDownloadStep.sampling), isEmpty);
          return;
        }
        if (mode.startsWith('pause-')) {
          var permissions = 0;
          await controller.updateNow(mayRestart: () {
            permissions++;
            return true;
          });
          expect(didPause, isTrue, reason: 'Expected active download step for $mode');
          final paused = controller.progress.value;
          expect(paused.bytesPerSecond, isNull);
          expect(paused.source, isNull);
          expect(paused.toJson()['downloadStep'], isNull);
          if (mode == 'pause-cancel') {
            expect(paused.errorCode, 'cancelled');
            expect(history.any((s) => s.phase.name == 'paused'), isFalse);
            return;
          }
          expect(paused.phase.name, 'paused');
          expect(permissions, 1);
          expect(paused.actualSha256, isNull);
          if (mode == 'pause-manifest') expect(manifests, 0);
          if (mode == 'pause-sampling') expect(probes, isEmpty);
          if (await cache.exists()) {
            final lock = await File(p.join(cache.path, 'download.lock')).open(mode: FileMode.append);
            try {
              await lock.lock();
            } finally {
              await lock.close();
            }
            final work = await cache.parent.parent.list().toList();
            expect(work.where((f) => p.basename(f.path).startsWith('work-')), isEmpty);
          }
          final before = manifests;
          if (mode == 'pause-retire' || mode == 'pause-channel') {
            if (mode == 'pause-retire') {
              controller.cancel();
              expect(controller.progress.value.errorCode, 'cancelled');
            } else {
              await controller.setChannel(UpdateChannel.prerelease);
              expect(controller.progress.value.phase, UpdatePhase.idle);
            }
            await controller.resume();
            expect(manifests, before);
            return;
          }
          await controller.setDownloadSource(DownloadSourcePreferences(
            mode: DownloadSourceMode.officialDirect,
          ));
          final resuming = controller.resume();
          await controller.resume();
          await resuming;
          expect(manifests, before + 1);
          expect(permissions, 1);
          expect(writes.last, 2);
          final end = controller.progress.value;
          if (mode == 'pause-wrong') {
            expect(end.phase, UpdatePhase.failed);
            expect(end.actualSha256, isNull);
          } else {
            expect(end.phase, UpdatePhase.readyToApply, reason: end.errorMessage);
            expect(end.actualSha256, _sha);
          }
          return;
        }
        await controller.download();
        final result = controller.progress.value;
        if (mode == 'cancel') {
          expect(result.errorCode, 'cancelled');
          expect(probes, isNotEmpty);
          expect(writes, isEmpty);
          expect(progress.every((n) => n == 0), isTrue);
          return;
        }
        if (mode == 'digest') {
          expect(result.phase, UpdatePhase.failed);
          expect(result.actualSha256, isNull);
          expect(writes, isNotEmpty);
          expect(result.errorCode, 'digestMismatch');
          return;
        }
        expect(
          result.phase,
          UpdatePhase.readyToApply,
          reason: result.errorMessage,
        );
        expect(result.actualSha256, _sha);
        expect(result.receivedBytes, _bytes.length);
        expect(progress.reduce((a, b) => a > b ? a : b), _bytes.length);
        if (['direct', 'custom', 'signed'].contains(mode)) {
          expect(probes, isEmpty);
          expect(writes, [mode == 'custom' ? -1 : 2]);
        } else {
          expect(probes, unorderedEquals([0, 1]));
          expect(writes, [
            ['fast-second', '416-first', 'invalid-first'].contains(mode)
                ? 1
                : 0,
          ]);
        }
        if (mode == 'fast-second') {
          probes.clear();
          await controller.download();
          expect(controller.progress.value.source, DownloadHitSource.cache);
          expect(probes, isEmpty);
          expect(writes, [1]);
        }
      }, mapping);
    });
  }
}
