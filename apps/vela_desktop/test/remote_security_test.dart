import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/emby/emby_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/jellyfin/jellyfin_media_source_adapter.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/storage/credentials/credential_store.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

class _Vault implements CredentialStore {
  final memory = MemoryCredentialStore();
  final writes = <String>[];
  @override
  Future<void> write(String ref, Uint8List bytes) {
    writes.add(ref);
    return memory.write(ref, bytes);
  }

  @override
  Future<void> delete(String ref) => memory.delete(ref);
  @override
  Future<bool> contains(String ref) => memory.contains(ref);
  @override
  Future<T> withSecret<T>(String ref, FutureOr<T> Function(Uint8List) action) =>
      memory.withSecret(ref, action);
}

void main() {
  late WorkspaceLibraryCoordinator library;
  late _Vault vault;
  late VelaDataDir data;
  late VelaNetworkSettingsStore settings;
  const login = RemoteCredentialPayload(
    username: 'viewer',
    password: 'fixture',
  );
  final auth = login.basicAuthHeader();
  MediaSourceEndpoint dav(Uri uri, [String? ref = 'original']) =>
      MediaSourceEndpoint(
        endpointId: 'nas',
        kind: MediaSourceKind.privateCloud,
        displayName: 'NAS',
        baseUri: uri,
        protocol: MediaSourceProtocol.webdav,
        credentialRef: ref,
      );
  Future<MediaSourceEndpoint> saved() async =>
      (await library.listEndpoints()).single;
  Future<HttpServer> listen(
    InternetAddress address,
    List<(String, String?)> hits,
  ) async {
    final server = await HttpServer.bind(address, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      hits.add((r.method, r.headers.value('authorization')));
      await r.drain<void>();
      r.response.statusCode = 207;
      r.response.write('<multistatus xmlns="DAV:"/>');
      await r.response.close();
    });
    return server;
  }

  setUp(() async {
    final old = VelaNetworkSettingsStore.instance;
    settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
      initial: const VelaNetworkSettings(proxyMode: VelaProxyMode.direct),
    );
    addTearDown(() {
      VelaNetworkSettingsStore.instance = old;
      settings.dispose();
    });
    final temp = await Directory.systemTemp.createTemp('vela-scope-');
    addTearDown(() => temp.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    vault = _Vault();
    library = WorkspaceLibraryCoordinator(
      catalogRepository: repo,
      credentialStore: vault,
      dataDir: data,
    );
    addTearDown(library.dispose);
  });

  test(
    'wire origins normalize DAV aliases, host case, IPv6 and default ports',
    () {
      final original = dav(Uri.parse('davs://NAS.Example:443/a'));
      expect(
        matchesCredentialScope(
          original,
          MediaSourceProtocol.webdav,
          Uri.parse('https://nas.example/b'),
        ),
        isTrue,
      );
      expect(
        matchesCredentialScope(
          dav(Uri.parse('https://[::1]/a')),
          MediaSourceProtocol.webdav,
          Uri.parse('https://[0:0:0:0:0:0:0:1]:443/b'),
        ),
        isTrue,
      );
      expect(
        matchesCredentialScope(
          original,
          MediaSourceProtocol.emby,
          Uri.parse('https://nas.example/b'),
        ),
        isFalse,
      );
    },
  );

  test('unbound legacy payload and cross-service imports never reach authentication', () async {
    final hits = <(String, String?)>[];
    final server = await listen(InternetAddress.loopbackIPv4, hits);
    final uri = Uri.http('127.0.0.1:${server.port}', '/');
    await vault.write(
      'original',
      utf8.encode('{"username":"viewer","password":"fixture"}'),
    );
    expect(
      (await library.testEndpointConnection(dav(uri))).status,
      ConnectionStatus.authFailed,
    );
    await library.saveEndpoint(dav(uri), credential: login);
    final original = await saved();
    final emby = MediaSourceEndpoint.fromJson({
      ...original.toJson(),
      'protocol': 'emby',
    });
    final jellyfin = MediaSourceEndpoint.fromJson({
      ...original.toJson(),
      'protocol': 'jellyfin',
    });
    expect(
      (await EmbyMediaSourceAdapter(
        endpoint: emby,
        credentialStore: vault,
      ).authenticate()).status,
      ConnectionStatus.authFailed,
    );
    expect(
      (await JellyfinMediaSourceAdapter(
        endpoint: jellyfin,
        credentialStore: vault,
      ).authenticate()).status,
      ConnectionStatus.authFailed,
    );
    expect(hits, isEmpty);
  });

  test(
    'session refresh after rotation cannot recreate a retired reference',
    () async {
      final emby = MediaSourceEndpoint.fromJson({
        ...dav(Uri.parse('https://nas.example')).toJson(),
        'protocol': 'emby',
      });
      await library.saveEndpoint(emby, credential: login);
      final old = (await saved()).credentialRef!;
      final pending = await vault.withSecret(
        old,
        RemoteCredentialPayload.fromBytes,
      );
      await library.saveEndpoint(emby, credential: login);
      expect(await vault.contains(old), isFalse);
      await writeEndpointCredential(
        vault,
        old,
        pending.withSession(accessToken: 'late', userId: 'viewer'),
      );
      expect(await vault.contains(old), isFalse);
      expect(await vault.contains((await saved()).credentialRef!), isTrue);
    },
  );

  for (final change in ['host', 'port', 'downgrade']) {
    test(
      'DAV $change blocks imported ref before network and refuses blank edit',
      () async {
        final hits = <(String, String?)>[];
        final server = await listen(InternetAddress.loopbackIPv4, hits);
        final target = Uri.http('127.0.0.1:${server.port}', '/dav');
        final original = switch (change) {
          'host' => target.replace(host: 'localhost'),
          'port' => target.replace(
            port: server.port == 65535 ? 65534 : server.port + 1,
          ),
          _ => target.replace(scheme: 'https'),
        };
        await library.saveEndpoint(dav(original), credential: login);
        final changed = dav(target, (await saved()).credentialRef);
        final report = await library.testEndpointConnection(changed);
        expect(hits, isEmpty);
        expect(report.status, ConnectionStatus.authFailed);
        await expectLater(library.saveEndpoint(changed), throwsArgumentError);
        expect((await saved()).baseUri, original);
      },
    );
  }
  test('same origin path edit, deferred SQLite failure and rotation', () async {
    final hits = <(String, String?)>[];
    final server = await listen(InternetAddress.loopbackIPv4, hits);
    final uri = Uri.http('127.0.0.1:${server.port}', '/dav');
    await library.saveEndpoint(dav(uri), credential: login);
    final old = (await saved()).credentialRef!;
    final next = dav(uri.replace(path: '/folder'), old);
    await library.saveEndpoint(next);
    expect((await saved()).credentialRef, old);
    final db = sqlite3.open(data.child('library/vela.db'));
    addTearDown(db.close);
    db.execute('CREATE TABLE missing (id INTEGER PRIMARY KEY)');
    db.execute(
      'CREATE TABLE deferred_check (id INTEGER REFERENCES missing(id) DEFERRABLE INITIALLY DEFERRED)',
    );
    db.execute(
      'CREATE TRIGGER reject_update AFTER UPDATE ON media_source_endpoints BEGIN INSERT INTO deferred_check VALUES(1); END',
    );
    const replacement = RemoteCredentialPayload(
      username: 'viewer',
      password: 'updated',
    );
    await expectLater(
      library.saveEndpoint(next, credential: replacement),
      throwsA(anything),
    );
    expect(vault.writes, hasLength(2));
    expect(vault.writes.last, isNot(old));
    expect(await vault.contains(vault.writes.last), isFalse);
    expect((await saved()).credentialRef, old);
    expect((await library.testEndpointConnection(await saved())).ok, isTrue);
    expect(hits.single, ('PROPFIND', auth));
    db.execute('DROP TRIGGER reject_update');
    await library.saveEndpoint(next, credential: replacement);
    expect(await vault.contains(old), isFalse);
    expect((await saved()).credentialRef, vault.writes.last);
    expect((await library.testEndpointConnection(await saved())).ok, isTrue);
    expect(hits.last, ('PROPFIND', replacement.basicAuthHeader()));
  });

  test(
    'authenticated DAV bypasses global proxy on IPv4, IPv6, localhost and LAN',
    () async {
      final intercepted = <(String, String?)>[];
      final proxy = await listen(InternetAddress.loopbackIPv4, intercepted);
      await settings.update(
        VelaNetworkSettings(
          proxyMode: VelaProxyMode.custom,
          customProxyUrl: 'http://127.0.0.1:${proxy.port}',
        ),
      );
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      final lan = interfaces.expand((i) => i.addresses).where((ip) {
        final b = ip.rawAddress;
        return b[0] == 10 ||
            b[0] == 192 && b[1] == 168 ||
            b[0] == 172 && b[1] >= 16 && b[1] <= 31;
      }).firstOrNull;
      if (const bool.fromEnvironment('VELA_REQUIRE_LAN')) {
        expect(
          lan,
          isNotNull,
          reason: 'LAN coverage requires a local RFC1918 interface',
        );
      }
      for (final address in [
        InternetAddress.loopbackIPv4,
        InternetAddress.loopbackIPv6,
        ?lan,
      ]) {
        final hits = <(String, String?)>[];
        final origin = await listen(address, hits);
        for (final host in [
          address.address,
          if (address.isLoopback && address.type == InternetAddressType.IPv4)
            'localhost',
        ]) {
          final uri = Uri(
            scheme: 'http',
            host: host,
            port: origin.port,
            path: '/dav',
          );
          await library.saveEndpoint(dav(uri), credential: login);
          final report = await library.testEndpointConnection(await saved());
          expect(intercepted, isEmpty);
          expect(report.ok, isTrue);
          expect(hits.removeLast(), ('PROPFIND', auth));
        }
      }
    },
  );
}
