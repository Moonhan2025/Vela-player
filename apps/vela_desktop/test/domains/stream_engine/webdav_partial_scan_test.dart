import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_path.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

String _prop(String xml, int code) =>
    '<propstat><prop>$xml</prop><status>HTTP/1.1 $code</status></propstat>';

String _entry(String path, String props) =>
    '<response><href>$path</href>$props</response>';

final _fileProp = _prop('<resourcetype/>', 200);
final _dirProp = _prop('<resourcetype><collection/></resourcetype>', 200);

http.Response _multistatus(String selfPath, List<String> entries) =>
    http.Response(
      '<multistatus xmlns="DAV:">${_entry(selfPath, _dirProp)}'
      '${entries.join()}</multistatus>',
      207,
    );

http.Response _dirList(String selfPath, {List<String> dirs = const [], List<String> files = const []}) =>
    _multistatus(selfPath, [
      for (final d in dirs) _entry(d, _dirProp),
      for (final f in files) _entry(f, _fileProp),
    ]);

final class _WebdavTestRig {
  _WebdavTestRig._({
    required this.root,
    required this.dataDir,
    required this.store,
    required this.endpoint,
    required this.repo,
    required this.coordinator,
  });

  final Directory root;
  final VelaDataDir dataDir;
  final MemoryCredentialStore store;
  final MediaSourceEndpoint endpoint;
  SqliteLibraryRepository repo;
  WorkspaceLibraryCoordinator coordinator;
  final requests = <String>[];
  Future<http.Response> Function(http.Request request) handler =
      (_) async => http.Response('', 500);

  static Future<_WebdavTestRig> create() async {
    final root = await Directory.systemTemp.createTemp('vela_webdav_partial_');
    final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final repo = await SqliteLibraryRepository.open(dataDir);
    final endpoint = MediaSourceEndpoint(
      endpointId: 'webdav-nas',
      kind: MediaSourceKind.privateCloud,
      displayName: 'WebDAV NAS',
      baseUri: Uri.parse('https://nas.example.invalid'),
      protocol: MediaSourceProtocol.webdav,
      credentialRef: 'vault:webdav-nas',
    );
    await repo.catalogTransaction((tx) => tx.putEndpoint(endpoint));
    final store = MemoryCredentialStore();
    await writeEndpointCredential(
      store,
      'vault:webdav-nas',
      const RemoteCredentialPayload(username: 'viewer', password: 'stub'),
      endpoint: endpoint,
    );
    late _WebdavTestRig rig;
    WorkspaceLibraryCoordinator buildCoordinator() => WorkspaceLibraryCoordinator(
          catalogRepository: rig.repo,
          dataDir: dataDir,
          credentialStore: store,
          remoteAdapterFactory: (ep, creds) => WebdavMediaSourceAdapter(
            endpoint: ep,
            credentialStore: creds,
            timeout: const Duration(milliseconds: 500),
            createClient: () => MockClient((req) {
              rig.requests.add('${req.method} ${req.url.path}');
              return rig.handler(req);
            }),
          ),
        );
    final placeholder = WorkspaceLibraryCoordinator(
      catalogRepository: repo,
      dataDir: dataDir,
      credentialStore: store,
    );
    rig = _WebdavTestRig._(
      root: root,
      dataDir: dataDir,
      store: store,
      endpoint: endpoint,
      repo: repo,
      coordinator: placeholder,
    );
    await placeholder.dispose();
    rig.coordinator = buildCoordinator();
    return rig;
  }

  Future<void> reopen() async {
    await coordinator.dispose();
    await repo.close();
    repo = await SqliteLibraryRepository.open(dataDir);
    coordinator = WorkspaceLibraryCoordinator(
      catalogRepository: repo,
      dataDir: dataDir,
      credentialStore: store,
      remoteAdapterFactory: (ep, creds) => WebdavMediaSourceAdapter(
        endpoint: ep,
        credentialStore: creds,
        timeout: const Duration(milliseconds: 500),
        createClient: () => MockClient((req) {
          requests.add('${req.method} ${req.url.path}');
          return handler(req);
        }),
      ),
    );
  }

  Future<WorkspaceScanSummary> scan(
    Future<http.Response> Function(http.Request request) nextHandler,
  ) async {
    requests.clear();
    handler = nextHandler;
    return coordinator.scanEndpoint(endpoint.endpointId);
  }

  Future<Map<String, SourceItemAvailability>> availabilityByPath() =>
      repo.readCatalogSnapshot((v) async {
        final items = await v.sourceItems();
        final facts = await v.factsForKeys(items.map((i) => i.key));
        return {
          for (final item in items)
            WebdavPath.joinSegments(
              WebdavPath.decodeIdentifierToSegments(item.providerItemId),
            ): facts[item.key]!.availability,
        };
      });

  Future<DateTime?> lastScannedAt() => repo.readCatalogSnapshot(
        (v) async => (await v.endpoints()).single.lastScannedAt,
      );

  Future<void> dispose() async {
    await coordinator.dispose();
    await repo.close();
    await root.delete(recursive: true);
  }
}

void main() {
  late _WebdavTestRig rig;

  setUp(() async {
    rig = await _WebdavTestRig.create();
  });

  tearDown(() async {
    await rig.dispose();
  });

  test('A returns 403 while healthy sibling B still ingests new episode and preserves A', () async {
    final seed = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv']),
          _ => http.Response('', 404),
        });
    expect(seed.succeeded, isTrue);
    expect(seed.itemCount, 2);
    final initialStamp = await rig.lastScannedAt();
    expect(initialStamp, isNotNull);

    final res = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => http.Response('', 403),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']),
          _ => http.Response('', 404),
        });

    expect(res.succeeded, isFalse);
    expect(res.cancelled, isFalse);
    expect(res.connectionStatus, ConnectionStatus.forbidden);
    expect(res.itemCount, 2);
    expect(res.message, contains('部分目录无法访问，已保留原记录'));
    expect(res.message, contains('重试'));
    expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
    expect(rig.requests, ['PROPFIND /', 'PROPFIND /A/', 'PROPFIND /B/']);
    expect(await rig.lastScannedAt(), initialStamp);

    final beforeReopen = await rig.availabilityByPath();
    expect(beforeReopen, {
      '/A/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep02.mkv': SourceItemAvailability.available,
    });

    await rig.reopen();
    expect(await rig.availabilityByPath(), beforeReopen);
    expect(await rig.lastScannedAt(), initialStamp);
  });

  test('healthy sibling before 403 and multiple healthy siblings after 403 all ingest', () async {
    final seed = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/', '/C/']),
          '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv']),
          '/C/' => _dirList('/C/', files: ['/C/Ep01.mkv']),
          _ => http.Response('', 404),
        });
    expect(seed.succeeded, isTrue);

    // Reverse order: B healthy first, A 403 second.
    final reverseRes = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/B/', '/A/']),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']),
          '/A/' => http.Response('', 403),
          _ => http.Response('', 404),
        });
    expect(reverseRes.succeeded, isFalse);
    expect(reverseRes.connectionStatus, ConnectionStatus.forbidden);
    expect(reverseRes.message, contains('部分目录无法访问，已保留原记录'));
    expect(await rig.availabilityByPath(), {
      '/A/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep02.mkv': SourceItemAvailability.available,
      '/C/Ep01.mkv': SourceItemAvailability.available,
    });

    // A 403 first, B and C healthy after.
    final multiRes = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/', '/C/']),
          '/A/' => http.Response('', 403),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv', '/B/Ep03.mkv']),
          '/C/' => _dirList('/C/', files: ['/C/Ep01.mkv', '/C/Ep02.mkv']),
          _ => http.Response('', 404),
        });
    expect(multiRes.succeeded, isFalse);
    expect(multiRes.connectionStatus, ConnectionStatus.forbidden);
    expect(multiRes.itemCount, 5);
    expect(multiRes.message, contains('部分目录无法访问，已保留原记录'));
    expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
    expect(await rig.availabilityByPath(), {
      '/A/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep02.mkv': SourceItemAvailability.available,
      '/B/Ep03.mkv': SourceItemAvailability.available,
      '/C/Ep01.mkv': SourceItemAvailability.available,
      '/C/Ep02.mkv': SourceItemAvailability.available,
    });
  });

  test('root 403 fails instead of reporting partial success', () async {
    await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/']),
          '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
          _ => http.Response('', 404),
        });
    final initialStamp = await rig.lastScannedAt();

    final res = await rig.scan((_) async => http.Response('', 403));
    expect(res.succeeded, isFalse);
    expect(res.connectionStatus, ConnectionStatus.forbidden);
    expect(res.itemCount, 0);
    expect(res.message, isNot(contains('部分目录无法访问')));
    expect(rig.requests, ['PROPFIND /']);
    expect(await rig.lastScannedAt(), initialStamp);
    expect(await rig.availabilityByPath(), {
      '/A/Ep01.mkv': SourceItemAvailability.available,
    });
  });

  for (final (label, nextHandler, expectedStatus) in [
    (
      '401 authFailed',
      (http.Request req) async => switch (req.url.path) {
            '/' => _dirList('/', dirs: ['/A/', '/B/']),
            '/A/' => http.Response('', 401),
            '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']),
            _ => http.Response('', 404),
          },
      ConnectionStatus.authFailed,
    ),
    (
      '500 server error',
      (http.Request req) async => switch (req.url.path) {
            '/' => _dirList('/', dirs: ['/A/', '/B/']),
            '/A/' => http.Response('', 500),
            '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']),
            _ => http.Response('', 404),
          },
      ConnectionStatus.protocolError,
    ),
    (
      'network disconnect',
      (http.Request req) async {
        if (req.url.path == '/') return _dirList('/', dirs: ['/A/', '/B/']);
        if (req.url.path == '/A/') throw http.ClientException('connection reset');
        return _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']);
      },
      ConnectionStatus.unreachable,
    ),
    (
      'timeout',
      (http.Request req) async {
        if (req.url.path == '/') return _dirList('/', dirs: ['/A/', '/B/']);
        if (req.url.path == '/A/') throw TimeoutException('request timed out');
        return _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']);
      },
      ConnectionStatus.timeout,
    ),
  ]) {
    test('non-root $label breaks immediately without visiting sibling B', () async {
      await rig.scan((req) async => switch (req.url.path) {
            '/' => _dirList('/', dirs: ['/A/', '/B/']),
            '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
            '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv']),
            _ => http.Response('', 404),
          });
      final initialStamp = await rig.lastScannedAt();

      final res = await rig.scan(nextHandler);
      expect(res.succeeded, isFalse);
      expect(res.connectionStatus, expectedStatus);
      expect(rig.requests, ['PROPFIND /', 'PROPFIND /A/']);
      expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
      expect(await rig.lastScannedAt(), initialStamp);
      expect(await rig.availabilityByPath(), {
        '/A/Ep01.mkv': SourceItemAvailability.available,
        '/B/Ep01.mkv': SourceItemAvailability.available,
      });
    });
  }

  test('non-root malformed 207 XML marks incomplete protocolError and preserves old items', () async {
    await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv']),
          _ => http.Response('', 404),
        });
    final initialStamp = await rig.lastScannedAt();

    final res = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => http.Response('<multistatus><response>', 207),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv']),
          _ => http.Response('', 404),
        });

    expect(res.succeeded, isFalse);
    expect(res.connectionStatus, ConnectionStatus.protocolError);
    expect(res.message, contains('重试'));
    expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
    expect(await rig.lastScannedAt(), initialStamp);
    expect(await rig.availabilityByPath(), {
      '/A/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep01.mkv': SourceItemAvailability.available,
    });
  });

  test('cancelling mid-traversal after 403 aborts without persisting partial batch', () async {
    final enteredB = Completer<void>();
    final releaseB = Completer<http.Response>();
    final revBefore = rig.coordinator.catalogRevisionListenable.value;

    final pending = rig.scan((req) async {
      if (req.url.path == '/') return _dirList('/', dirs: ['/A/', '/B/']);
      if (req.url.path == '/A/') return http.Response('', 403);
      if (req.url.path == '/B/') {
        enteredB.complete();
        return releaseB.future;
      }
      return http.Response('', 404);
    });

    await enteredB.future;
    await rig.coordinator.cancelEndpointScan(rig.endpoint.endpointId);
    releaseB.complete(_dirList('/B/', files: ['/B/Stale.mkv']));

    final res = await pending;
    expect(res.cancelled, isTrue);
    expect(res.succeeded, isFalse);
    expect(rig.coordinator.catalogRevisionListenable.value, revBefore);
    expect(await rig.availabilityByPath(), isEmpty);
    expect(await rig.lastScannedAt(), isNull);
  });

  test('changing endpoint config mid-traversal aborts without persisting stale batch', () async {
    final enteredB = Completer<void>();
    final releaseB = Completer<http.Response>();
    final revBefore = rig.coordinator.catalogRevisionListenable.value;

    final pending = rig.scan((req) async {
      if (req.url.path == '/') return _dirList('/', dirs: ['/A/', '/B/']);
      if (req.url.path == '/A/') return http.Response('', 403);
      if (req.url.path == '/B/') {
        enteredB.complete();
        return releaseB.future;
      }
      return http.Response('', 404);
    });

    await enteredB.future;
    await rig.coordinator.saveEndpoint(
      MediaSourceEndpoint(
        endpointId: rig.endpoint.endpointId,
        kind: rig.endpoint.kind,
        displayName: 'Renamed NAS',
        baseUri: rig.endpoint.baseUri,
        protocol: rig.endpoint.protocol,
        credentialRef: rig.endpoint.credentialRef,
      ),
    );
    final revAfterSave = rig.coordinator.catalogRevisionListenable.value;
    expect(revAfterSave, greaterThan(revBefore));
    releaseB.complete(_dirList('/B/', files: ['/B/Stale.mkv']));

    final res = await pending;
    expect(res.cancelled, isTrue);
    expect(res.succeeded, isFalse);
    expect(rig.coordinator.catalogRevisionListenable.value, revAfterSave);
    expect(await rig.availabilityByPath(), isEmpty);
    expect(await rig.lastScannedAt(), isNull);
  });

  test('rescan succeeds and advances last_scanned_at after A permission recovers', () async {
    final seed = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv']),
          _ => http.Response('', 404),
        });
    expect(seed.succeeded, isTrue);
    final initialStamp = await rig.lastScannedAt();
    expect(initialStamp, isNotNull);

    final partial = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => http.Response('', 403),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']),
          _ => http.Response('', 404),
        });
    expect(partial.succeeded, isFalse);
    expect(partial.connectionStatus, ConnectionStatus.forbidden);
    expect(await rig.lastScannedAt(), initialStamp);

    await Future<void>.delayed(const Duration(milliseconds: 20));
    final recovered = await rig.scan((req) async => switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/A/', '/B/']),
          '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv', '/A/Ep02.mkv']),
          '/B/' => _dirList('/B/', files: ['/B/Ep01.mkv', '/B/Ep02.mkv']),
          _ => http.Response('', 404),
        });

    expect(recovered.succeeded, isTrue);
    expect(recovered.connectionStatus, ConnectionStatus.ok);
    expect(recovered.itemCount, 4);
    expect(recovered.message, '扫描完成');
    final nextStamp = await rig.lastScannedAt();
    expect(nextStamp, isNotNull);
    expect(nextStamp!.isAfter(initialStamp!), isTrue);
    expect(await rig.availabilityByPath(), {
      '/A/Ep01.mkv': SourceItemAvailability.available,
      '/A/Ep02.mkv': SourceItemAvailability.available,
      '/B/Ep01.mkv': SourceItemAvailability.available,
      '/B/Ep02.mkv': SourceItemAvailability.available,
    });
  });
}
