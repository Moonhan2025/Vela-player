import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/jellyfin/jellyfin_media_source_adapter.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

// Signal actual queue admission, keeping all reads and writes on SQLite.
final class _ScanCatalog extends Fake implements LibraryCatalogRepository {
  _ScanCatalog(this.repo);

  final SqliteLibraryRepository repo;
  final snapshotQueued = Completer<void>();
  final writeQueued = Completer<void>();
  Future<void> Function()? afterFinish;

  @override
  Future<T> readCatalogSnapshot<T>(
    Future<T> Function(LibraryCatalogSnapshot) read,
  ) {
    final pending = repo.readCatalogSnapshot(read);
    if (!snapshotQueued.isCompleted) snapshotQueued.complete();
    return pending;
  }

  @override
  Future<T> catalogTransaction<T>(
    Future<T> Function(LibraryCatalogTransaction) write,
  ) {
    final hook = afterFinish;
    final pending = repo.catalogTransaction(
      (tx) => write(hook == null ? tx : _ScanWrite(tx, hook)),
    );
    if (!writeQueued.isCompleted) writeQueued.complete();
    return pending;
  }
}

final class _ScanWrite extends Fake implements LibraryCatalogTransaction {
  _ScanWrite(this.tx, this.afterFinish);

  final LibraryCatalogTransaction tx;
  final Future<void> Function() afterFinish;

  @override
  Future<List<LibrarySeriesRecord>> series() => tx.series();

  @override
  Future<List<MediaSourceEndpoint>> endpoints() => tx.endpoints();

  @override
  Future<Map<SourceItemKey, SourceItemFacts>> factsForKeys(Iterable<SourceItemKey> keys) => tx.factsForKeys(keys);

  @override
  Future<void> putSeries(LibrarySeriesRecord series) => tx.putSeries(series);

  @override
  Future<void> applyScanBatch(LibraryScanBatch batch) =>
      tx.applyScanBatch(batch);

  @override
  Future<void> finishScan(LibraryScanCompletion completion) async {
    await tx.finishScan(completion);
    await afterFinish();
  }
}

void main() {
  late Directory root;
  late SqliteLibraryRepository repo;
  late _ScanCatalog catalog;
  late WorkspaceLibraryCoordinator library;
  late Completer<void> requested;
  late Completer<http.Response> reply;
  late int requests;

  http.Response movie(String id) => http.Response(
    '{"Items":[{"Id":"$id","Name":"$id","Type":"Movie"}],"TotalRecordCount":1}',
    200,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela_scan_cancel_');
    final data = VelaDataDir.resolve({
      'LOCALAPPDATA': p.join(root.path, 'data'),
    });
    repo = await SqliteLibraryRepository.open(data);
    final media = Directory(p.join(root.path, 'media'))..createSync();
    File(p.join(media.path, 'Show - 01.mkv')).writeAsStringSync('video');
    await repo.catalogTransaction((tx) async {
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: 'local',
          kind: MediaSourceKind.localFile,
          displayName: 'Local',
          baseUri: Uri.directory(media.path),
          protocol: MediaSourceProtocol.localDirectory,
        ),
      );
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: 'remote',
          kind: MediaSourceKind.privateCloud,
          displayName: 'Remote',
          baseUri: Uri.parse('https://nas.example.invalid'),
          protocol: MediaSourceProtocol.jellyfin,
          credentialRef: 'vault:remote',
        ),
      );
    });
    final store = MemoryCredentialStore();
    await writeEndpointCredential(
      store,
      'vault:remote',
      const RemoteCredentialPayload(userId: 'viewer', accessToken: 'stub'),
      endpoint: (await repo.readCatalogSnapshot((view) => view.endpoints())).singleWhere((ep) => ep.endpointId == 'remote'),
    );
    requested = Completer<void>();
    reply = Completer<http.Response>();
    requests = 0;
    catalog = _ScanCatalog(repo);
    library = WorkspaceLibraryCoordinator(
      catalogRepository: catalog,
      dataDir: data,
      credentialStore: store,
      remoteAdapterFactory: (endpoint, credentials) =>
          JellyfinMediaSourceAdapter(
            endpoint: endpoint,
            credentialStore: credentials,
            createClient: () => MockClient((_) async {
              if (++requests > 1) return movie('fresh');
              requested.complete();
              return reply.future;
            }),
          ),
    );
  });

  tearDown(() async {
    if (!reply.isCompleted) reply.complete(movie('late'));
    await library.dispose();
    await repo.close();
    await root.delete(recursive: true);
  });

  Future<void> withBusyCatalog(Future<void> Function() action) async {
    final locked = Completer<void>();
    final release = Completer<void>();
    final busy = repo.catalogTransaction((_) async {
      locked.complete();
      await release.future;
    });
    await locked.future;
    try {
      await action().timeout(const Duration(seconds: 3));
    } finally {
      release.complete();
      await busy;
    }
  }

  Future<void> expectUnchanged() async {
    expect(library.catalogRevisionListenable.value, 0);
    await repo.readCatalogSnapshot((view) async {
      expect(await view.series(), isEmpty);
      expect(await view.sourceItems(), isEmpty);
      expect(
        (await view.endpoints()).map((ep) => ep.lastScannedAt),
        everyElement(isNull),
      );
    });
  }

  for (final id in ['local', 'remote']) {
    test('cancel $id while its endpoint snapshot is queued', () async {
      late Future<WorkspaceScanSummary> pending;
      reply.complete(movie('stale'));
      await withBusyCatalog(() async {
        pending = library.scanEndpoint(id);
        await catalog.snapshotQueued.future;
        await library.cancelEndpointScan(id);
      });
      expect((await pending).cancelled, isTrue);
      expect(requests, 0);
      await expectUnchanged();
    });
  }

  test('late cancelled remote response cannot overwrite a rescan', () async {
    final old = library.scanEndpoint('remote');
    await requested.future;
    await library.cancelEndpointScan('remote');
    expect((await library.scanEndpoint('remote')).succeeded, isTrue);
    reply.complete(movie('stale'));
    expect((await old).cancelled, isTrue);
    expect(library.catalogRevisionListenable.value, 1);
    await repo.readCatalogSnapshot((view) async {
      final items = await view.sourceItems();
      expect(items.map((item) => item.providerItemId), ['fresh']);
      final facts = await view.factsForKeys([items.single.key]);
      expect(
        facts.values.single.availability,
        SourceItemAvailability.available,
      );
    });
  });

  test('cancel remote while its final transaction is queued', () async {
    final pending = library.scanEndpoint('remote');
    await requested.future;
    await withBusyCatalog(() async {
      reply.complete(movie('stale'));
      await catalog.writeQueued.future;
      await library.cancelEndpointScan('remote');
    });
    expect((await pending).cancelled, isTrue);
    await expectUnchanged();
  });

  test('new remote request owns the endpoint when the first finishes late', () async {
    final old = library.scanEndpoint('remote');
    await requested.future;
    expect((await library.scanEndpoint('remote')).succeeded, isTrue);
    reply.complete(movie('stale'));
    expect((await old).cancelled, isTrue);
    expect(library.catalogRevisionListenable.value, 1);
    final items = await repo.readCatalogSnapshot((view) => view.sourceItems());
    expect(items.single.providerItemId, 'fresh');
  });

  test('disabled endpoint rejects an in-flight response', () async {
    final old = library.scanEndpoint('remote');
    await requested.future;
    await library.setEndpointEnabled('remote', false);
    reply.complete(movie('stale'));
    expect((await old).cancelled, isTrue);
    expect(await repo.readCatalogSnapshot((view) => view.sourceItems()), isEmpty);
  });

  test('cancellation stops a full page without a total before the next GET', () async {
    final old = library.scanEndpoint('remote');
    await requested.future;
    await library.cancelEndpointScan('remote');
    final items = List.filled(200, '{"Id":"X","Name":"X","Type":"Movie"}');
    reply.complete(http.Response('{"Items":[${items.join(',')}]}', 200));
    expect((await old).cancelled, isTrue);
    expect(requests, 1);
    await expectUnchanged();
  });

  test(
    'cancel after finishScan rolls back series, batches and timestamp',
    () async {
      catalog.afterFinish = () => library.cancelEndpointScan('remote');
      reply.complete(movie('stale'));
      expect((await library.scanEndpoint('remote')).cancelled, isTrue);
      await expectUnchanged();
    },
  );

  test('cancelled remote failure is reported as cancellation', () async {
    final pending = library.scanEndpoint('remote');
    await requested.future;
    await library.cancelEndpointScan('remote');
    reply.complete(http.Response('', 503));
    expect((await pending).cancelled, isTrue);
    await expectUnchanged();
  });

  test('dispose during remote request leaves catalog untouched', () async {
    final pending = library.scanEndpoint('remote');
    await requested.future;
    await library.dispose();
    reply.complete(movie('late'));
    expect((await pending).cancelled, isTrue);
    await expectUnchanged();
  });
}
