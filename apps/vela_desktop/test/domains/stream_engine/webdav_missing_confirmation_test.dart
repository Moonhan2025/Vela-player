import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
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
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

String _prop(String xml, int code) =>
    '<propstat><prop>$xml</prop><status>HTTP/1.1 $code</status></propstat>';

String _entry(String path, String props) =>
    '<response><href>$path</href>$props</response>';

final _fileProp = _prop('<resourcetype/>', 200);
final _dirProp = _prop('<resourcetype><collection/></resourcetype>', 200);

http.Response _dirList(
  String selfPath, {
  List<String> dirs = const [],
  List<String> files = const [],
}) => http.Response(
  '<multistatus xmlns="DAV:">${_entry(selfPath, _dirProp)}'
  '${[for (final d in dirs) _entry(d, _dirProp), for (final f in files) _entry(f, _fileProp)].join()}'
  '</multistatus>',
  207,
);

List<String> _epFiles(String dir, int count, {int start = 1}) => [
  for (var i = start; i < start + count; i++)
    '$dir/Ep${i.toString().padLeft(2, '0')}.mkv',
];

final class _InjectingCatalog extends Fake implements LibraryCatalogRepository {
  _InjectingCatalog(this.inner);

  final SqliteLibraryRepository inner;
  Future<void> Function(LibraryCatalogTransaction tx)? beforeFinish;
  bool _injected = false;

  @override
  Future<T> readCatalogSnapshot<T>(
    Future<T> Function(LibraryCatalogSnapshot) read,
  ) => inner.readCatalogSnapshot(read);

  @override
  Future<T> catalogTransaction<T>(
    Future<T> Function(LibraryCatalogTransaction) write,
  ) => inner.catalogTransaction(
    (tx) => write(_InjectingTx(tx, this)),
  );
}

final class _InjectingTx extends Fake implements LibraryCatalogTransaction {
  _InjectingTx(this.tx, this.owner);

  final LibraryCatalogTransaction tx;
  final _InjectingCatalog owner;

  @override
  Future<List<MediaSourceEndpoint>> endpoints() => tx.endpoints();

  @override
  Future<List<LibrarySeriesRecord>> series() => tx.series();

  @override
  Future<List<SourceItemRef>> sourceItems({String? seriesCanonicalId}) =>
      tx.sourceItems(seriesCanonicalId: seriesCanonicalId);

  @override
  Future<Map<SourceItemKey, SourceItemFacts>> factsForKeys(
    Iterable<SourceItemKey> keys,
  ) => tx.factsForKeys(keys);

  @override
  Future<void> putSeries(LibrarySeriesRecord series) => tx.putSeries(series);

  @override
  Future<void> putEndpoint(MediaSourceEndpoint endpoint) =>
      tx.putEndpoint(endpoint);

  @override
  Future<void> applyScanBatch(LibraryScanBatch batch) async {
    await tx.applyScanBatch(batch);
    final hook = owner.beforeFinish;
    if (hook != null && !owner._injected) {
      owner._injected = true;
      await hook(tx);
    }
  }

  @override
  Future<void> finishScan(LibraryScanCompletion completion) =>
      tx.finishScan(completion);
}

final class _ConfirmRig {
  _ConfirmRig._({
    required this.root,
    required this.dataDir,
    required this.store,
    required this.endpoint,
    required this.repo,
    required this.catalog,
    required this.coordinator,
  });

  final Directory root;
  final VelaDataDir dataDir;
  final MemoryCredentialStore store;
  final MediaSourceEndpoint endpoint;
  SqliteLibraryRepository repo;
  _InjectingCatalog catalog;
  WorkspaceLibraryCoordinator coordinator;
  final requests = <String>[];
  Future<http.Response> Function(http.Request req) handler =
      (_) async => http.Response('', 500);

  static Future<_ConfirmRig> create() async {
    final root = await Directory.systemTemp.createTemp('vela_webdav_confirm_');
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
    final catalog = _InjectingCatalog(repo);
    late _ConfirmRig rig;
    WorkspaceLibraryCoordinator build() => WorkspaceLibraryCoordinator(
      catalogRepository: rig.catalog,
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
    final stub = WorkspaceLibraryCoordinator(
      catalogRepository: catalog,
      dataDir: dataDir,
      credentialStore: store,
    );
    rig = _ConfirmRig._(
      root: root,
      dataDir: dataDir,
      store: store,
      endpoint: endpoint,
      repo: repo,
      catalog: catalog,
      coordinator: stub,
    );
    await stub.dispose();
    rig.coordinator = build();
    return rig;
  }

  Future<void> reopen() async {
    await coordinator.dispose();
    await repo.close();
    repo = await SqliteLibraryRepository.open(dataDir);
    catalog = _InjectingCatalog(repo);
    coordinator = WorkspaceLibraryCoordinator(
      catalogRepository: catalog,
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

  Future<void> seed({
    required List<String> healthy,
    required List<String> toRemove,
  }) async {
    final all = [...healthy, ...toRemove];
    requests.clear();
    handler = (req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/show/']),
      '/show/' => _dirList('/show/', files: all),
      _ => http.Response('', 404),
    };
    final res = await coordinator.scanEndpoint(endpoint.endpointId);
    expect(res.succeeded, isTrue);
    expect(res.itemCount, all.length);
  }

  Future<WorkspaceScanSummary> autoScan(
    Future<http.Response> Function(http.Request req) next,
  ) {
    requests.clear();
    handler = next;
    return coordinator.scanEndpoint(endpoint.endpointId);
  }

  Future<WorkspaceScanSummary> confirmMissing(
    Future<http.Response> Function(http.Request req) next, {
    void Function(int checked, int total, int remaining)? onProgress,
  }) {
    requests.clear();
    handler = next;
    return coordinator.confirmMissingForEndpoint(
      endpoint.endpointId,
      onProgress: onProgress,
    );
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
  late _ConfirmRig rig;

  setUp(() async {
    rig = await _ConfirmRig.create();
  });

  tearDown(() async {
    await rig.dispose();
  });

  test('automatic scan: 4 missing sends 4 HEADs and completes', () async {
    final healthy = ['/show/Keep.mkv'];
    final removed4 = _epFiles('/show', 4);
    await rig.seed(healthy: healthy, toRemove: removed4);

    final res4 = await rig.autoScan((req) async {
      if (req.method == 'HEAD') return http.Response('', 404);
      return switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      };
    });
    expect(res4.succeeded, isTrue);
    expect(res4.pendingMissingCount, 0);
    expect(rig.requests.where((r) => r.startsWith('HEAD ')).length, 4);
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
  });

  for (final count in [5, 9]) {
    test('automatic scan: $count missing sends 0 HEADs and records pending count', () async {
      final healthy = ['/show/Keep.mkv'];
      final removed = _epFiles('/show', count, start: 10 + count * 10);
      await rig.seed(healthy: healthy, toRemove: removed);
      final stamp = await rig.lastScannedAt();

      final res = await rig.autoScan((req) async {
        if (req.method == 'HEAD') return http.Response('', 404);
        return switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/show/']),
          '/show/' => _dirList('/show/', files: healthy),
          _ => http.Response('', 404),
        };
      });
      expect(res.succeeded, isFalse);
      expect(res.pendingMissingCount, count);
      expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
      expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), count);
      expect(await rig.lastScannedAt(), stamp);
      final avail = await rig.availabilityByPath();
      for (final path in removed) {
        expect(avail[path], SourceItemAvailability.available);
      }
    });
  }

  for (final count in [5, 9]) {
    test('active confirmation succeeds for $count missing items in bounded batches with monotonic progress', () async {
      final healthy = ['/show/Keep.mkv'];
      final removed = _epFiles('/show', count);
      await rig.seed(healthy: healthy, toRemove: removed);
      final initialStamp = await rig.lastScannedAt();

      final autoRes = await rig.autoScan((req) async => switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      });
      expect(autoRes.succeeded, isFalse);
      expect(autoRes.pendingMissingCount, count);

      await Future<void>.delayed(const Duration(milliseconds: 20));
      final progress = <(int, int, int)>[];
      final res = await rig.confirmMissing(
        (req) async {
          if (req.method == 'HEAD') return http.Response('', 404);
          return switch (req.url.path) {
            '/' => _dirList('/', dirs: ['/show/']),
            '/show/' => _dirList('/show/', files: healthy),
            _ => http.Response('', 404),
          };
        },
        onProgress: (checked, total, remaining) =>
            progress.add((checked, total, remaining)),
      );

      expect(res.succeeded, isTrue);
      expect(res.cancelled, isFalse);
      expect(rig.requests.where((r) => r.startsWith('PROPFIND ')), hasLength(2));
      expect(rig.requests.where((r) => r.startsWith('HEAD ')), hasLength(count));
      expect(progress, [
        for (var i = 1; i <= count; i++) (i, count, count - i),
      ]);
      expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
      final nextStamp = await rig.lastScannedAt();
      expect(nextStamp!.isAfter(initialStamp!), isTrue);

      final avail = await rig.availabilityByPath();
      expect(avail['/show/Keep.mkv'], SourceItemAvailability.available);
      for (final path in removed) {
        expect(avail[path], SourceItemAvailability.missing);
      }

      await rig.reopen();
      expect(await rig.availabilityByPath(), avail);
      expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
    });
  }

  test('hard cap rejects 65 unseen items with 0 HEADs and preserves all records', () async {
    final healthy = ['/show/Keep.mkv'];
    final removed = _epFiles('/show', 65);
    await rig.seed(healthy: healthy, toRemove: removed);
    final stamp = await rig.lastScannedAt();

    final autoRes = await rig.autoScan((req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/show/']),
      '/show/' => _dirList('/show/', files: healthy),
      _ => http.Response('', 404),
    });
    expect(autoRes.succeeded, isFalse);
    expect(autoRes.pendingMissingCount, 65);

    final confirmRes = await rig.confirmMissing((req) async {
      if (req.method == 'HEAD') return http.Response('', 404);
      return switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      };
    });
    expect(confirmRes.succeeded, isFalse);
    expect(confirmRes.message, contains('64'));
    expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
    expect(await rig.lastScannedAt(), stamp);
    final avail = await rig.availabilityByPath();
    for (final path in removed) {
      expect(avail[path], SourceItemAvailability.available);
    }
  });

  for (final (label, faultResponse, expectedStatus) in [
    ('200 reappeared', (_) async => http.Response('', 200), ConnectionStatus.protocolError),
    ('403 forbidden', (_) async => http.Response('', 403), ConnectionStatus.forbidden),
    ('401 authFailed', (_) async => http.Response('', 401), ConnectionStatus.authFailed),
    (
      '302 redirect',
      (_) async => http.Response('', 302, headers: {'location': '/other.mkv'}),
      ConnectionStatus.protocolError,
    ),
    ('204 empty response', (_) async => http.Response('', 204), ConnectionStatus.protocolError),
    ('500 server error', (_) async => http.Response('', 500), ConnectionStatus.protocolError),
    (
      'network disconnect',
      (_) async => throw http.ClientException('connection reset'),
      ConnectionStatus.unreachable,
    ),
    (
      'timeout',
      (_) async => throw TimeoutException('timed out'),
      ConnectionStatus.timeout,
    ),
  ]) {
    test('aborts all-or-nothing when HEAD batch hits $label', () async {
      final healthy = ['/show/Keep.mkv'];
      final removed = _epFiles('/show', 5);
      await rig.seed(healthy: healthy, toRemove: removed);
      final stamp = await rig.lastScannedAt();

      await rig.autoScan((req) async => switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      });

      var headCount = 0;
      final res = await rig.confirmMissing((req) async {
        if (req.method == 'HEAD') {
          headCount++;
          if (headCount == 3) return faultResponse(req);
          return http.Response('', 404);
        }
        return switch (req.url.path) {
          '/' => _dirList('/', dirs: ['/show/']),
          '/show/' => _dirList('/show/', files: healthy),
          _ => http.Response('', 404),
        };
      });

      expect(res.succeeded, isFalse);
      expect(res.connectionStatus, expectedStatus);
      expect(headCount, 3);
      expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
      expect(await rig.lastScannedAt(), stamp);
      final avail = await rig.availabilityByPath();
      for (final path in removed) {
        expect(avail[path], SourceItemAvailability.available);
      }
    });
  }

  test('cancelling mid-batch stops subsequent HEADs, keeps old items, and retries safely', () async {
    final healthy = ['/show/Keep.mkv'];
    final removed = _epFiles('/show', 9);
    await rig.seed(healthy: healthy, toRemove: removed);
    final stamp = await rig.lastScannedAt();

    final enteredThird = Completer<void>();
    final releaseThird = Completer<http.Response>();
    var heads = 0;
    final pending = rig.confirmMissing((req) async {
      if (req.method == 'HEAD') {
        heads++;
        if (heads == 3) {
          enteredThird.complete();
          return releaseThird.future;
        }
        return http.Response('', 404);
      }
      return switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      };
    });

    await enteredThird.future;
    await rig.coordinator.cancelEndpointScan(rig.endpoint.endpointId);
    releaseThird.complete(http.Response('', 404));

    final cancelled = await pending;
    expect(cancelled.cancelled, isTrue);
    expect(cancelled.succeeded, isFalse);
    expect(heads, 3);
    expect(await rig.lastScannedAt(), stamp);
    for (final path in removed) {
      expect((await rig.availabilityByPath())[path], SourceItemAvailability.available);
    }

    // Retry cleanly succeeds.
    final retried = await rig.confirmMissing((req) async {
      if (req.method == 'HEAD') return http.Response('', 404);
      return switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      };
    });
    expect(retried.succeeded, isTrue);
    final avail = await rig.availabilityByPath();
    for (final path in removed) {
      expect(avail[path], SourceItemAvailability.missing);
    }
  });

  test('editing, disabling, or cold restarting invalidates pending missing state', () async {
    final healthy = ['/show/Keep.mkv'];
    final removed = _epFiles('/show', 5);
    await rig.seed(healthy: healthy, toRemove: removed);

    await rig.autoScan((req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/show/']),
      '/show/' => _dirList('/show/', files: healthy),
      _ => http.Response('', 404),
    });
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 5);

    // Edit invalidates.
    await rig.coordinator.saveEndpoint(
      MediaSourceEndpoint.fromJson({
        ...rig.endpoint.toJson(),
        'displayName': 'Renamed NAS',
      }),
    );
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);

    // Re-trigger pending, then disable invalidates.
    await rig.autoScan((req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/show/']),
      '/show/' => _dirList('/show/', files: healthy),
      _ => http.Response('', 404),
    });
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 5);
    await rig.coordinator.setEndpointEnabled(rig.endpoint.endpointId, false);
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);

    // Re-enable, re-trigger pending, then reopen (cold restart) invalidates.
    await rig.coordinator.setEndpointEnabled(rig.endpoint.endpointId, true);
    await rig.autoScan((req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/show/']),
      '/show/' => _dirList('/show/', files: healthy),
      _ => http.Response('', 404),
    });
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 5);
    await rig.reopen();
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
  });

  test('C-01 non-root 403 prevents entering missing confirmation and keeps pending count 0', () async {
    final healthy = ['/B/Keep.mkv'];
    final removed = _epFiles('/B', 5);
    rig.requests.clear();
    rig.handler = (req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/A/', '/B/']),
      '/A/' => _dirList('/A/', files: ['/A/Ep01.mkv']),
      '/B/' => _dirList('/B/', files: [...healthy, ...removed]),
      _ => http.Response('', 404),
    };
    expect((await rig.coordinator.scanEndpoint(rig.endpoint.endpointId)).succeeded, isTrue);
    final stamp = await rig.lastScannedAt();

    final autoRes = await rig.autoScan((req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/A/', '/B/']),
      '/A/' => http.Response('', 403),
      '/B/' => _dirList('/B/', files: healthy),
      _ => http.Response('', 404),
    });
    expect(autoRes.succeeded, isFalse);
    expect(autoRes.connectionStatus, ConnectionStatus.forbidden);
    expect(autoRes.pendingMissingCount, 0);
    expect(rig.coordinator.pendingMissingCount(rig.endpoint.endpointId), 0);
    expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
    expect(await rig.lastScannedAt(), stamp);

    final confirmRes = await rig.confirmMissing((req) async => switch (req.url.path) {
      '/' => _dirList('/', dirs: ['/A/', '/B/']),
      '/A/' => http.Response('', 403),
      '/B/' => _dirList('/B/', files: healthy),
      _ => http.Response('', 404),
    });
    expect(confirmRes.succeeded, isFalse);
    expect(confirmRes.connectionStatus, ConnectionStatus.forbidden);
    expect(rig.requests.where((r) => r.startsWith('HEAD ')), isEmpty);
    expect(await rig.lastScannedAt(), stamp);
    final avail = await rig.availabilityByPath();
    expect(avail['/A/Ep01.mkv'], SourceItemAvailability.available);
    for (final path in removed) {
      expect(avail[path], SourceItemAvailability.available);
    }
  });

  test('in-transaction liveUnseen guard blocks finishScan if an unverified old item appears', () async {
    final healthy = ['/show/Keep.mkv'];
    final removed = _epFiles('/show', 5);
    await rig.seed(healthy: healthy, toRemove: removed);
    final stamp = await rig.lastScannedAt();

    rig.catalog.beforeFinish = (tx) async {
      final rogueId = WebdavPath.encodeProviderItemId('/show/RogueUnverified.mkv');
      final ref = SourceItemRef(
        endpointId: rig.endpoint.endpointId,
        providerItemId: rogueId,
        kind: MediaSourceKind.privateCloud,
      );
      await tx.applyScanBatch(
        LibraryScanBatch(
          endpointId: rig.endpoint.endpointId,
          scanSessionId: 'rogue-concurrent',
          items: [
            (
              item: ref,
              facts: SourceItemFacts(
                sourceKey: ref.key,
                availability: SourceItemAvailability.available,
              ),
              metadata: null,
            ),
          ],
        ),
      );
    };

    final res = await rig.confirmMissing((req) async {
      if (req.method == 'HEAD') return http.Response('', 404);
      return switch (req.url.path) {
        '/' => _dirList('/', dirs: ['/show/']),
        '/show/' => _dirList('/show/', files: healthy),
        _ => http.Response('', 404),
      };
    });

    expect(res.succeeded, isFalse);
    expect(res.connectionStatus, ConnectionStatus.protocolError);
    expect(res.message, contains('未核验'));
    expect(await rig.lastScannedAt(), stamp);
    final avail = await rig.availabilityByPath();
    for (final path in removed) {
      expect(avail[path], SourceItemAvailability.available);
    }
    expect(avail['/show/RogueUnverified.mkv'], SourceItemAvailability.available);
  });

  testWidgets('WorkspaceSourcesView shows confirm-missing button, triggers callback, and displays progress while active', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences.defaults);
    final ep = MediaSourceEndpoint(
      endpointId: 'dav-1',
      kind: MediaSourceKind.privateCloud,
      protocol: MediaSourceProtocol.webdav,
      displayName: 'Anime WebDAV',
      baseUri: Uri.parse('https://nas.example.invalid'),
      credentialRef: 'vault:dav-1',
    );
    final confirmed = <String>[];
    final cancelled = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: tokens,
          child: Scaffold(
            body: WorkspaceSourcesView(
              endpoints: [
                WorkspaceSourceEndpointModel(
                  endpoint: ep,
                  availability: SourceItemAvailability.available,
                  pendingMissingCount: 5,
                ),
              ],
              selectedEndpointId: 'dav-1',
              onSelectEndpoint: (_) {},
              onScanEndpoint: (_) {},
              onConfirmMissingEndpoint: confirmed.add,
              onCancelScan: cancelled.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.widgetList<FilledButton>(find.byType(FilledButton)).length, 1);
    final btn = find.byKey(const ValueKey<String>('workspace-sources-confirm-missing'));
    expect(btn, findsOneWidget);
    expect(find.text('分批核对缺失 (5)'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('workspace-sources-pending-missing-hint')), findsOneWidget);

    await tester.tap(btn);
    expect(confirmed, ['dav-1']);

    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: tokens,
          child: Scaffold(
            body: WorkspaceSourcesView(
              endpoints: [
                WorkspaceSourceEndpointModel(
                  endpoint: ep,
                  availability: SourceItemAvailability.available,
                  pendingMissingCount: 5,
                  scanProgress: const WorkspaceSourceScanProgress(
                    statusLabel: '正在核对缺失项（剩余 2 项）…',
                    processedCount: 3,
                    totalCount: 5,
                    fraction: 0.6,
                  ),
                ),
              ],
              selectedEndpointId: 'dav-1',
              onSelectEndpoint: (_) {},
              onScanEndpoint: (_) {},
              onConfirmMissingEndpoint: confirmed.add,
              onCancelScan: cancelled.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(btn, findsNothing);
    expect(find.text('正在核对缺失项（剩余 2 项）…'), findsOneWidget);
    expect(find.text('3 / 5 · 60%'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('workspace-sources-cancel-scan')));
    expect(cancelled, ['dav-1']);
  });
}
