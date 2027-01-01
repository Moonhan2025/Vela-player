import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/subtitles/secure_external_subtitle_loader.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_path.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_propfind_parser.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import 'm2_media_server_w3b_test.dart'
    show MockNasHarness, ScanPages, verifyRemoteRescan;

void main() {
  group('WebDAV rescan', () {
    String prop(String xml, int code) => '<propstat><prop>$xml</prop>'
        '<status>HTTP/1.1 $code</status></propstat>';
    String entry(String path, String props) =>
        '<response><href>$path</href>$props</response>';
    http.Response multi(String body, [String? self = '/']) =>
        http.Response('<multistatus xmlns="DAV:">'
            '${self == null ? '' : entry(self, prop('<resourcetype><collection/></resourcetype>', 200))}'
            '$body</multistatus>', 207);
    final file = prop('<resourcetype/>', 200);
    const folder = '<resourcetype><collection/></resourcetype>';
    final known = prop(folder, 200);
    final a = entry('/A.mkv', file);
    final child = ('/dir/', multi(entry('/dir/B.mkv', file), '/dir/'));
    (String, http.Response) root(String props) =>
        ('/', multi(a + entry('/dir/', props)));
    final initial = [root(known), child];
    void rescan(String name, ScanPages pages, {
      ConnectionStatus status = ConnectionStatus.ok, int itemCount = 2,
    }) => test(name, () => verifyRemoteRescan(
        MediaSourceProtocol.webdav, WebdavPath.encodeProviderItemId('/dir/B.mkv'),
        initial, pages, status: status, partial: status != ConnectionStatus.ok,
        itemCount: status == ConnectionStatus.ok ? itemCount : 1));

    for (final code in [403, 404, 500]) {
      rescan('unknown folder $code', [root(prop(folder, code))],
          status: ConnectionStatus.protocolError);
    }
    rescan('missing status', [root('<propstat><prop>$folder</prop></propstat>')],
        status: ConnectionStatus.protocolError);
    rescan('no type', [root(prop('<displayname>dir</displayname>', 200))],
        status: ConnectionStatus.protocolError);
    rescan('unknown self', [
      root(known),
      ('/dir/', multi(entry('/dir/', prop(folder, 403)), null)),
    ], status: ConnectionStatus.protocolError);
    final optional = prop('<getetag/>', 404);
    rescan('optional 404', [
      root(known + optional),
      ('/dir/', multi(entry('/dir/B.mkv', optional + file), '/dir/')),
    ]);
    rescan('remove and restore', [
      ('/', multi(a)), ('HEAD /dir/B.mkv', http.Response('', 404)),
    ], itemCount: 1);
    rescan('missing href', [('/', multi('$a<response>$file</response>'))],
        status: ConnectionStatus.protocolError);
    rescan('missing self', [('/', multi(a, null))],
        status: ConnectionStatus.protocolError);
    rescan('failed resource even with good properties', [
      ('/', multi(a + entry('/dir/', '<status>HTTP/1.1 403</status>$known'))),
    ], status: ConnectionStatus.protocolError);
    rescan('subdirectory forbidden', [
      root(known), ('/dir/', http.Response('', 403)),
    ], status: ConnectionStatus.forbidden);
    rescan('silently omitted resource still present', [
      ('/', multi(a)), ('HEAD /dir/B.mkv', http.Response('', 200)),
    ], status: ConnectionStatus.protocolError);
    rescan('silently omitted resource permission changed', [
      ('/', multi(a)), ('HEAD /dir/B.mkv', http.Response('', 403)),
    ], status: ConnectionStatus.forbidden);
    rescan('do not follow a redirect to establish absence', [
      ('/', multi(a)),
      ('HEAD /dir/B.mkv', http.Response('', 302, headers: {'location': '/other'})),
    ], status: ConnectionStatus.protocolError);
    rescan('207 includes unrelated grandchild', [
      ('/', multi(a + entry('/dir/other.mkv', file))),
    ], status: ConnectionStatus.protocolError);
    rescan('duplicate file with conflicting type', [
      ('/', multi(a + entry('/A.mkv', known))),
    ], status: ConnectionStatus.protocolError);
    rescan('truncated subdirectory XML', [
      root(known), ('/dir/', http.Response('<multistatus><response>', 207)),
    ], status: ConnectionStatus.protocolError);
    for (final (count, cancel, expectedHeads) in [
      (4, false, 4), (5, false, 0), (4, true, 1),
    ]) {
      test('unseen $count, cancel $cancel bounds confirmation requests', () async {
        final ep = MediaSourceEndpoint(
          endpointId: 'nas', kind: MediaSourceKind.privateCloud,
          baseUri: Uri.parse('https://nas.example.invalid'),
          protocol: MediaSourceProtocol.webdav, displayName: 'NAS',
        );
        final requests = <String>[];
        final adapter = WebdavMediaSourceAdapter(
          endpoint: ep,
          createClient: () => MockClient((req) async {
            requests.add('${req.method} ${req.url.path}');
            if (req.method == 'PROPFIND') return multi(a);
            return http.Response('', 404);
          }),
        );
        final result = adapter.scanToBatches(
          scanSessionId: 'bounded',
          unseen: (_) async => [
            for (var i = 0; i < count; i++) SourceItemRef(
              endpointId: ep.endpointId, kind: ep.kind,
              providerItemId: WebdavPath.encodeProviderItemId('/old/$i.mkv'),
            ),
          ],
          checkActive: () {
            if (cancel && requests.length > 1) throw StateError('cancelled');
          },
        );
        if (cancel) {
          await expectLater(result, throwsStateError);
        } else {
          expect((await result).completion.mayMarkMissing, count == 4);
        }
        expect(requests, [
          'PROPFIND /', for (var i = 0; i < expectedHeads; i++) 'HEAD /old/$i.mkv',
        ]);
      });
    }
  });

  group('WebDAV path encoding & XML namespace tolerance (unit)', () {
    test('single-pass percent encoding/decoding prevents double encoding and rejects traversal', () {
      final base = Uri.parse('http://127.0.0.1:8080/webdav');
      const relSegs = ['番剧', '[Sub] 冰之城墙', '100%20[a#b?c].mkv'];
      final built = WebdavPath.buildRequestUri(base, relSegs);

      // Single-pass: literal '%20' becomes '%2520', '#' -> '%23', '?' -> '%3F'.
      // Must NEVER become '%252520'.
      expect(
        built.toString(),
        'http://127.0.0.1:8080/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/100%2520%5Ba%23b%3Fc%5D.mkv',
      );
      expect(built.hasFragment, isFalse);
      expect(built.hasQuery, isFalse);

      // Round-trip decoding from href must recover exact original segments once.
      final decoded = WebdavPath.decodeHrefToRelativeSegments(base, built.path);
      expect(decoded, relSegs);
      expect(WebdavPath.buildRequestUri(base, decoded), built);

      // Traversal & escape attempts must throw FormatException.
      for (final bad in [
        '/webdav/../secret.txt',
        '/webdav/%2e%2e/secret.txt',
        '/webdav/a\\b.mkv',
        '/other/file.mkv',
        'http://evil.invalid/webdav/01.mkv',
      ]) {
        expect(
          () => WebdavPath.decodeHrefToRelativeSegments(base, bad),
          throwsFormatException,
          reason: 'Must reject $bad',
        );
      }

      // dav:// and davs:// schemes convert cleanly.
      expect(
        WebdavPath.toHttpBaseUri(Uri.parse('davs://nas.example:5006/anime/')),
        Uri.parse('https://nas.example:5006/anime'),
      );
    });

    test('parses d:, D:, default DAV: namespaces and filters non-200 propstats', () {
      final base = Uri.parse('http://127.0.0.1:8080/webdav');
      for (final xml in [
        '''<?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/webdav/%E7%95%AA%E5%89%A7/ep01.mkv</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype/>
                <D:getcontentlength>4096</D:getcontentlength>
                <D:getlastmodified>Mon, 01 Jan 2024 00:00:00 GMT</D:getlastmodified>
                <D:getetag>"abc-123"</D:getetag>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
            <D:propstat>
              <D:prop><D:getcontentlength>999999</D:getcontentlength></D:prop>
              <D:status>HTTP/1.1 404 Not Found</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>''',
        '''<?xml version="1.0" encoding="utf-8"?>
        <multistatus xmlns="DAV:">
          <response>
            <href>/webdav/%E7%95%AA%E5%89%A7/ep01.mkv</href>
            <propstat>
              <prop>
                <resourcetype/>
                <getcontentlength>4096</getcontentlength>
                <getlastmodified>2024-01-01T00:00:00Z</getlastmodified>
                <getetag>W/"abc-123"</getetag>
              </prop>
              <status>HTTP/1.1 200 OK</status>
            </propstat>
          </response>
        </multistatus>''',
      ]) {
        final entries = WebdavPropfindParser.parseMultistatus(
          xml,
          baseHttpUri: base,
        );
        expect(entries, hasLength(1));
        final e = entries.single;
        expect(e.relativePath, '/番剧/ep01.mkv');
        expect(e.isDirectory, isFalse);
        expect(e.sizeBytes, 4096);
        expect(e.etag, 'abc-123');
        expect(e.modifiedAt, DateTime.utc(2024, 1, 1));
      }
    });
  });

  group('WebDAV adapter against live mock_nas.mjs (G4)', () {
    late MockNasHarness nas;
    late String webdavUrl;
    late String username;
    late String password;
    late MemoryCredentialStore credStore;
    late MediaSourceEndpoint endpoint;
    late WebdavMediaSourceAdapter adapter;

    setUpAll(() async {
      nas = await MockNasHarness.spawn();
      final info = await nas.call({'action': 'start'});
      webdavUrl = info['webdavUrl'] as String;
      final creds = info['credentials'] as Map<String, Object?>;
      username = creds['username'] as String;
      password = creds['password'] as String;
    });

    tearDownAll(() async {
      await nas.dispose();
    });

    setUp(() async {
      await nas.call({'action': 'set_fault', 'fault': 'none', 'scope': 'all', 'delayMs': 0});
      credStore = MemoryCredentialStore();
      endpoint = MediaSourceEndpoint(
        endpointId: 'dav-nas',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Mock WebDAV NAS',
        baseUri: Uri.parse(webdavUrl),
        credentialRef: 'vault:dav-nas',
        protocol: MediaSourceProtocol.webdav,
      );
      await writeEndpointCredential(
        credStore,
        'vault:dav-nas',
        RemoteCredentialPayload(username: username, password: password),
        endpoint: endpoint,
      );
      adapter = WebdavMediaSourceAdapter(
        endpoint: endpoint,
        credentialStore: credStore,
      );
    });

    test('OPTIONS, PROPFIND Depth 0/1, Chinese paths, Range, GET, subtitles & SQLite scan', () async {
      expect((await adapter.probeOptions()).ok, isTrue);
      final report = await adapter.testConnectionReport();
      expect(report.ok, isTrue);
      expect(report.serverName, 'WebDAV');
      expect(await adapter.testConnection(), isTrue);

      final views = await adapter.discoverViews();
      expect(views.items.map((i) => i.displayTitle), containsAll(['番剧', '电影']));

      final animeDir = views.items.firstWhere((i) => i.displayTitle == '番剧');
      final subDirs = await adapter.browse(folderId: animeDir.id);
      expect(subDirs.items.single.displayTitle, '[Sub] 冰之城墙');

      final epPage = await adapter.browse(folderId: subDirs.items.single.id);
      expect(epPage.items, hasLength(1));
      final epItem = epPage.items.single;
      expect(epItem.displayTitle, '01 [1080p HEVC].mkv');
      expect(epItem.metadata['subtitleCount'], '2');

      // Incremental listing respects `since` timestamp.
      final changedAfter2023 = await adapter.listChanges(
        since: DateTime.utc(2023, 1, 1),
      );
      expect(changedAfter2023.items, hasLength(2));
      final changedAfter2025 = await adapter.listChanges(
        since: DateTime.utc(2025, 1, 1),
      );
      expect(changedAfter2025.items, isEmpty);

      // External subtitle discovery + SecureExternalSubtitleLoader download.
      final sourceKey = (endpointId: endpoint.endpointId, providerItemId: epItem.id);
      final subs = await adapter.listExternalSubtitles(sourceKey);
      expect(subs.map((s) => s.format), containsAll(['ass', 'srt']));
      final assTrack = subs.firstWhere((s) => s.format == 'ass');
      final desc = await adapter.describeSubtitle(sourceKey, assTrack);
      expect(desc.requiresAuthentication, isTrue);

      final tmpDir = await Directory.systemTemp.createTemp('vela-w3b-dav-');
      addTearDown(() => tmpDir.delete(recursive: true));
      final loader = SecureExternalSubtitleLoader(
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': tmpDir.path}),
      );
      addTearDown(loader.dispose);
      final mounted = <String>[];
      final loadedSub = await adapter.withSubtitleRequest(
        sourceKey,
        assTrack,
        (uri, headers) => loader.load(
          generation: 1,
          descriptor: desc,
          current: () => (generation: 1, sourceKey: sourceKey, version: null),
          uri: uri,
          headers: headers,
          mount: (path) async => mounted.add(path),
        ),
      );
      expect(loadedSub, isTrue);
      expect(File(mounted.single).readAsStringSync(), contains('Vela Mock ASS Subtitle'));

      // resolvePlayable & resolveSource + Range + HEAD + GET.
      final openReq = await adapter.resolvePlayable(epItem);
      expect(openReq.headers['Authorization'], startsWith('Basic '));

      final sourceRef = SourceItemRef(
        endpointId: endpoint.endpointId,
        providerItemId: epItem.id,
        kind: MediaSourceKind.privateCloud,
      );
      final fromRef = await adapter.resolveSource(sourceRef);
      expect(fromRef.uri, openReq.uri);

      final rangeResp = await adapter.probeRange(sourceRef, start: 0, end: 15);
      expect(rangeResp.statusCode, 206);
      expect(rangeResp.bodyBytes.sublist(0, 4), [0x1a, 0x45, 0xdf, 0xa3]);

      final headResp = await adapter.headItem(sourceRef);
      expect(headResp.statusCode, 200);
      expect(headResp.headers['content-length'], '4096');

      final fullResp = await adapter.getItem(sourceRef);
      expect(fullResp.statusCode, 200);
      expect(fullResp.bodyBytes, hasLength(4096));

      // Scan to SQLite v2 without overwriting existing progress/preferences.
      final repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': tmpDir.path}),
      );
      addTearDown(repo.close);

      final scanResult = await adapter.scanToBatches(scanSessionId: 'dav-scan-1');
      expect(scanResult.videoCount, 2);
      expect(
        scanResult.series.map((s) => s.displayTitle),
        containsAll(<String>['冰之城墙', '剧场版测试电影']),
      );
      await repo.catalogTransaction((tx) async {
        await tx.putEndpoint(endpoint);
        for (final s in scanResult.series) {
          await tx.putSeries(s);
        }
        for (final batch in scanResult.batches) {
          await tx.applyScanBatch(batch);
        }
        await tx.finishScan(scanResult.completion);
      });

      await repo.readCatalogSnapshot((v) async {
        final page = await v.querySeries(
          LibrarySeriesQuery(protocol: MediaSourceProtocol.webdav),
        );
        expect(page.items, hasLength(2));
        final items = await v.sourceItems();
        expect(items, hasLength(2));
        final facts = await v.factsForKeys(items.map((i) => i.key));
        expect(facts.values.every((f) => f.directPlay == true), isTrue);
      });

      // Pre-seeded watch progress & series preference must survive rescan (M2-R03).
      final firstItem = scanResult.batches.first.items.first.item;
      await repo.catalogTransaction((tx) async {
        await tx.commitProgress(
          ProgressCommit(
            episode: LogicalEpisodeKey(
              firstItem.seriesCanonicalId!,
              firstItem.episodeKey!,
            ),
            positionMs: 55000,
            durationMs: 120000,
            watchedMs: 35000,
            revision: 1,
            updatedAt: DateTime.utc(2026, 12, 14),
          ),
        );
        await tx.setPreference(
          firstItem.seriesCanonicalId!,
          const SeriesPreference(slotRef: 'custom', danmakuOffsetMs: 250),
        );
      });
      final rescan = await adapter.scanToBatches(scanSessionId: 'dav-scan-2');
      await repo.catalogTransaction((tx) async {
        for (final batch in rescan.batches) {
          await tx.applyScanBatch(batch);
        }
        await tx.finishScan(rescan.completion);
      });
      await repo.readCatalogSnapshot((v) async {
        final eps = await v.episodes(firstItem.seriesCanonicalId!);
        final epRec = eps.singleWhere((e) => e.episodeKey == firstItem.episodeKey);
        expect(epRec.lastPositionMs, 55000);
        expect(epRec.watchedMs, 35000);
        final pref = await v.resolvedPreference(firstItem.seriesCanonicalId!);
        expect(pref?.slotRef, 'custom');
        expect(pref?.danmakuOffsetMs, 250);
      });
    });

    test('wrong credentials return authFailed and anonymous endpoint sends empty headers', () async {
      final badStore = MemoryCredentialStore();
      final badEp = MediaSourceEndpoint(
        endpointId: 'dav-bad',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Bad Cred DAV',
        baseUri: Uri.parse(webdavUrl),
        credentialRef: 'vault:dav-bad',
        protocol: MediaSourceProtocol.webdav,
      );
      await writeEndpointCredential(
        badStore,
        'vault:dav-bad',
        RemoteCredentialPayload(username: username, password: 'wrong-password'),
        endpoint: badEp,
      );
      final badAdapter = WebdavMediaSourceAdapter(
        endpoint: badEp,
        credentialStore: badStore,
      );
      expect((await badAdapter.testConnectionReport()).status, ConnectionStatus.authFailed);
      expect(await badAdapter.testConnection(), isFalse);

      // Direct CLI startup of `node tool/vela_qa_mcp/mock_nas.mjs` + anonymous loopback server
      final anonServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => anonServer.close(force: true));
      final sawAuth = <bool>[];
      anonServer.listen((req) async {
        sawAuth.add(req.headers.value('authorization') != null);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('video', 'mp4');
        req.response.add([1, 2, 3, 4]);
        await req.response.close();
      });
      final anonEp = MediaSourceEndpoint(
        endpointId: 'dav-anon',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Anon DAV',
        baseUri: Uri.parse('http://127.0.0.1:${anonServer.port}/webdav'),
        protocol: MediaSourceProtocol.webdav,
      );
      final anonAdapter = WebdavMediaSourceAdapter(endpoint: anonEp);
      final openReq = await anonAdapter.resolveSource(
        SourceItemRef(
          endpointId: anonEp.endpointId,
          providerItemId: WebdavPath.encodeProviderItemId('/ep01.mkv'),
          kind: MediaSourceKind.privateCloud,
        ),
      );
      expect(openReq.headers, isEmpty);
      expect(sawAuth, [false]);
    });

    test('all 7 mock_nas fault injections and fault-clear recovery', () async {
      final ep = (await adapter.browse(
        folderId: (await adapter.browse(
          folderId: (await adapter.discoverViews())
              .items
              .firstWhere((i) => i.displayTitle == '番剧')
              .id,
        )).items.single.id,
      )).items.single;
      final ref = SourceItemRef(
        endpointId: endpoint.endpointId,
        providerItemId: ep.id,
        kind: MediaSourceKind.privateCloud,
      );

      // 1. auth_401
      await nas.call({'action': 'set_fault', 'fault': 'auth_401', 'scope': 'webdav'});
      expect((await adapter.testConnectionReport()).status, ConnectionStatus.authFailed);
      await expectLater(
        adapter.resolveSource(ref),
        throwsA(isA<PlaybackConnectionFailure>().having(
          (e) => e.report.status, 'status', ConnectionStatus.authFailed,
        )),
      );

      // 2. http_500
      await nas.call({'action': 'set_fault', 'fault': 'http_500', 'scope': 'webdav'});
      expect((await adapter.testConnectionReport()).status, ConnectionStatus.protocolError);

      // 3. missing_404
      await nas.call({'action': 'set_fault', 'fault': 'missing_404', 'scope': 'webdav'});
      expect((await adapter.testConnectionReport()).status, ConnectionStatus.notFound);
      await expectLater(
        adapter.resolveSource(ref),
        throwsA(isA<PlaybackConnectionFailure>().having(
          (e) => e.report.status, 'status', ConnectionStatus.notFound,
        )),
      );

      // 4. redirect_302 (same-origin in mock_nas -> safely resolved by SafeRedirectGuard)
      await nas.call({'action': 'set_fault', 'fault': 'redirect_302', 'scope': 'webdav'});
      final redirectedOpen = await adapter.resolveSource(ref);
      expect(redirectedOpen.uri, contains('_redirected=1'));

      // 5. slow_bytes with tight timeout -> timeout
      final fastTimeoutAdapter = WebdavMediaSourceAdapter(
        endpoint: endpoint,
        credentialStore: credStore,
        timeout: const Duration(milliseconds: 120),
      );
      await nas.call({
        'action': 'set_fault',
        'fault': 'slow_bytes',
        'scope': 'webdav',
        'delayMs': 600,
      });
      expect((await fastTimeoutAdapter.testConnectionReport()).status, ConnectionStatus.timeout);

      // 6. timeout
      await nas.call({
        'action': 'set_fault',
        'fault': 'timeout',
        'scope': 'webdav',
        'delayMs': 800,
      });
      expect((await fastTimeoutAdapter.testConnectionReport()).status, ConnectionStatus.timeout);

      // 7. drop_connection
      await nas.call({'action': 'set_fault', 'fault': 'drop_connection', 'scope': 'webdav'});
      expect((await adapter.testConnectionReport()).status, ConnectionStatus.unreachable);

      // Clear fault -> recovery!
      await nas.call({'action': 'set_fault', 'fault': 'none', 'scope': 'all', 'delayMs': 0});
      expect((await adapter.testConnectionReport()).status, ConnectionStatus.ok);
      final recovered = await adapter.probeRange(ref, start: 0, end: 7);
      expect(recovered.statusCode, 206);
    });

    test('cross-origin 302 is strictly rejected (2A) and credentials never leak across artifacts', () async {
      final secret = 'p:/?&+${base64Url.encode(List.generate(24, (_) => Random.secure().nextInt(256)))}';
      final basic = base64Encode(utf8.encode('$username:$secret'));
      final sentinels = [secret, basic, Uri.encodeComponent(secret)];

      final targetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => targetServer.close(force: true));
      final targetSawAuth = <bool>[];
      targetServer.listen((req) async {
        targetSawAuth.add(req.headers.value('authorization') != null);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('video', 'mp4');
        req.response.add([1, 2, 3]);
        await req.response.close();
      });

      final originServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => originServer.close(force: true));
      originServer.listen((req) async {
        req.response.statusCode = 302;
        req.response.headers.set(
          'location',
          'http://127.0.0.1:${targetServer.port}/video.mkv?echo=$secret',
        );
        await req.response.close();
      });

      final crossEp = MediaSourceEndpoint(
        endpointId: 'dav-cross',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Cross Origin DAV',
        baseUri: Uri.parse('http://127.0.0.1:${originServer.port}/webdav'),
        credentialRef: 'vault:dav-cross',
        protocol: MediaSourceProtocol.webdav,
      );
      final localCreds = MemoryCredentialStore();
      await writeEndpointCredential(
        localCreds,
        'vault:dav-cross',
        RemoteCredentialPayload(username: username, password: secret),
        endpoint: crossEp,
      );
      final crossAdapter = WebdavMediaSourceAdapter(
        endpoint: crossEp,
        credentialStore: localCreds,
      );

      final report = await crossAdapter.testConnectionReport();
      expect(report.status, ConnectionStatus.redirectedCrossOrigin);

      final ref = SourceItemRef(
        endpointId: crossEp.endpointId,
        providerItemId: WebdavPath.encodeProviderItemId('/ep01.mkv'),
        kind: MediaSourceKind.privateCloud,
      );
      late PlaybackConnectionFailure failure;
      try {
        await crossAdapter.resolveSource(ref);
        fail('Expected PlaybackConnectionFailure');
      } on PlaybackConnectionFailure catch (e) {
        failure = e;
      }
      expect(failure.report.status, ConnectionStatus.redirectedCrossOrigin);
      expect(targetSawAuth.every((saw) => !saw), isTrue);

      final serializedDump = [
        jsonEncode(crossEp.toJson()),
        report.safeMessage,
        failure.toString(),
        ref.providerItemId,
        ref.locator ?? '',
      ].join('\n');
      for (final s in sentinels) {
        expect(serializedDump.contains(s), isFalse);
      }
    });

    test('numeric/episode-only WebDAV filenames fall back to cleaned parent series directory (skipping Season folder)', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String prop(String href, {required bool isDir, int size = 4096}) =>
          '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
          '${isDir ? '<d:resourcetype><d:collection/></d:resourcetype>' : '<d:resourcetype/><d:getcontentlength>$size</d:getcontentlength>'}'
          '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';

      server.listen((req) async {
        final path = Uri.decodeComponent(req.uri.path);
        String body;
        if (path == '/webdav/' || path == '/webdav') {
          body = '<d:multistatus xmlns:d="DAV:">${prop('/webdav/', isDir: true)}${prop('/webdav/%E7%95%AA%E5%89%A7/', isDir: true)}${prop('/webdav/%E7%94%B5%E5%BD%B1/', isDir: true)}</d:multistatus>';
        } else if (path == '/webdav/番剧/' || path == '/webdav/番剧') {
          body = '<d:multistatus xmlns:d="DAV:">${prop('/webdav/%E7%95%AA%E5%89%A7/', isDir: true)}${prop('/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/', isDir: true)}</d:multistatus>';
        } else if (path == '/webdav/番剧/[Sub] 冰之城墙/' || path == '/webdav/番剧/[Sub] 冰之城墙') {
          body = '<d:multistatus xmlns:d="DAV:">'
              '${prop('/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/', isDir: true)}'
              '${prop('/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/01%20%5B1080p%20HEVC%5D.mkv', isDir: false)}'
              '${prop('/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/Season%2001/', isDir: true)}'
              '</d:multistatus>';
        } else if (path == '/webdav/番剧/[Sub] 冰之城墙/Season 01/' || path == '/webdav/番剧/[Sub] 冰之城墙/Season 01') {
          body = '<d:multistatus xmlns:d="DAV:">'
              '${prop('/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/Season%2001/', isDir: true)}'
              '${prop('/webdav/%E7%95%AA%E5%89%A7/%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/Season%2001/02.mkv', isDir: false)}'
              '</d:multistatus>';
        } else if (path == '/webdav/电影/' || path == '/webdav/电影') {
          body = '<d:multistatus xmlns:d="DAV:">'
              '${prop('/webdav/%E7%94%B5%E5%BD%B1/', isDir: true)}'
              '${prop('/webdav/%E7%94%B5%E5%BD%B1/%E5%89%A7%E5%9C%BA%E7%89%88%E6%B5%8B%E8%AF%95%E7%94%B5%E5%BD%B1.mkv', isDir: false)}'
              '</d:multistatus>';
        } else {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        req.response.statusCode = 207;
        req.response.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
        req.response.write('<?xml version="1.0" encoding="utf-8"?>$body');
        await req.response.close();
      });

      final ep = MediaSourceEndpoint(
        endpointId: 'dav-fallback',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Fallback DAV',
        baseUri: Uri.parse('http://127.0.0.1:${server.port}/webdav'),
        protocol: MediaSourceProtocol.webdav,
      );
      final localAdapter = WebdavMediaSourceAdapter(endpoint: ep);
      final result = await localAdapter.scanToBatches(scanSessionId: 'dav-fallback-1');
      expect(result.videoCount, 3);
      expect(result.series, hasLength(3));
      final titles = result.series.map((s) => s.displayTitle).toList();
      expect(titles, unorderedEquals(<String>['冰之城墙', '剧场版测试电影', '冰之城墙']));
    });
  });
}
