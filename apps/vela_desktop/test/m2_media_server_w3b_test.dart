import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/media/remote/common/direct_play_validator.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/emby/emby_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/jellyfin/jellyfin_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/subtitles/secure_external_subtitle_loader.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_media_source_adapter.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

String _resolveNodeExecutable() {
  final envExe = Platform.environment['NODE_EXE'];
  if (envExe != null && envExe.isNotEmpty && File(envExe).existsSync()) {
    return envExe;
  }
  final rawPath = Platform.environment['PATH'] ?? Platform.environment['Path'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  final binName = Platform.isWindows ? 'node.exe' : 'node';
  for (final rawDir in rawPath.split(sep)) {
    final cleaned = rawDir.trim().replaceAll('"', '');
    if (cleaned.isEmpty) continue;
    final candidate = File(p.join(cleaned, binName));
    if (candidate.existsSync()) return candidate.path;
  }
  return 'node';
}

String _resolveMockNasScript() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    final candidate = File(p.join(dir.path, 'tool', 'vela_qa_mcp', 'mock_nas.mjs'));
    if (candidate.existsSync()) return candidate.path;
    dir = dir.parent;
  }
  throw StateError('Cannot locate tool/vela_qa_mcp/mock_nas.mjs from ${Directory.current.path}');
}

final class MockNasHarness {
  MockNasHarness._(this._process, this._lines);

  final Process _process;
  final StreamIterator<String> _lines;

  static Future<MockNasHarness> spawn() async {
    final nodeExe = _resolveNodeExecutable();
    final scriptPath = _resolveMockNasScript();
    const driver = '''
import { pathToFileURL } from 'node:url';
import { createInterface } from 'node:readline';
const { mockNas } = await import(pathToFileURL(process.argv[2]).href);
const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  if (!line.trim()) return;
  try {
    const res = await mockNas(JSON.parse(line));
    process.stdout.write(JSON.stringify({ ok: true, result: res }) + '\\n');
  } catch (e) {
    process.stdout.write(JSON.stringify({ ok: false, error: String(e) }) + '\\n');
  }
});
const shutdown = async () => { await mockNas({ action: 'stop' }); process.exit(0); };
rl.on('close', () => { void shutdown(); });
process.once('SIGTERM', () => { void shutdown(); });
''';
    final proc = await Process.start(
      nodeExe,
      ['--input-type=module', '-e', driver, 'vela-driver', scriptPath],
    );
    final lines = StreamIterator(
      proc.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    return MockNasHarness._(proc, lines);
  }

  Future<Map<String, Object?>> call(Map<String, Object?> payload) async {
    _process.stdin.writeln(jsonEncode(payload));
    await _process.stdin.flush();
    if (!await _lines.moveNext()) {
      throw StateError('mock_nas harness exited unexpectedly');
    }
    final decoded = jsonDecode(_lines.current) as Map<String, Object?>;
    if (decoded['ok'] != true) {
      throw StateError('mock_nas error: ${decoded['error']}');
    }
    return decoded['result'] as Map<String, Object?>;
  }

  Future<void> dispose() async {
    try {
      await call({'action': 'stop'}).timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _process.stdin.close();
    } catch (_) {}
    _process.kill(ProcessSignal.sigterm);
    await _process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    await _lines.cancel();
  }
}

typedef ScanPages = List<(String, http.Response)>;

// Exercise the real coordinator and finishScan, including their failure reports.
Future<void> verifyRemoteRescan(
  MediaSourceProtocol protocol,
  String bId,
  ScanPages initial,
  ScanPages next, {
  ConnectionStatus? status = ConnectionStatus.ok,
  int itemCount = 2,
  bool partial = false,
  String? addedId,
  bool? missing,
  int? priorDepth,
  ScanPages? preflight,
  bool? nextDirectPlay,
}) async {
  final root = await Directory.systemTemp.createTemp('vela_remote_');
  addTearDown(() => root.delete(recursive: true));
  final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
  var repo = await SqliteLibraryRepository.open(data);
  addTearDown(() => repo.close());
  final endpoint = MediaSourceEndpoint(
    endpointId: 'nas', kind: MediaSourceKind.privateCloud, displayName: 'NAS',
    baseUri: Uri.parse('https://nas.example.invalid'), protocol: protocol,
    credentialRef: 'vault:nas',
  );
  await repo.catalogTransaction((tx) => tx.putEndpoint(endpoint));
  final store = MemoryCredentialStore();
  await writeEndpointCredential(store, 'vault:nas', const RemoteCredentialPayload(
    userId: 'viewer', accessToken: 'stub',
  ), endpoint: endpoint);

  late WorkspaceLibraryCoordinator library;
  late ScanPages pages;
  final requests = <String>[];
  http.Client client() => MockClient((request) async {
    final range = request.headers['Range'];
    requests.add(request.method == 'HEAD' ? 'HEAD ${request.url.path}' :
        range != null ? '$range ${request.url.path}' :
        request.url.queryParameters['Ids'] ?? request.url.queryParameters['StartIndex'] ?? request.url.path);
    if (requests.length > pages.length) return http.Response('', 500);
    if (status == null && pages == next) await library.cancelEndpointScan('nas');
    return pages[requests.length - 1].$2;
  });
  WorkspaceLibraryCoordinator connect() => WorkspaceLibraryCoordinator(
    catalogRepository: repo, dataDir: data, credentialStore: store,
    remoteAdapterFactory: (ep, creds) => switch (protocol) {
      MediaSourceProtocol.emby => EmbyMediaSourceAdapter(
        endpoint: ep, credentialStore: creds, createClient: client),
      MediaSourceProtocol.jellyfin => JellyfinMediaSourceAdapter(
        endpoint: ep, credentialStore: creds, createClient: client),
      MediaSourceProtocol.webdav => WebdavMediaSourceAdapter(
        endpoint: ep, credentialStore: creds, createClient: client),
      _ => throw UnsupportedError(protocol.name),
    },
  );
  library = connect();
  addTearDown(() => library.dispose());
  Future<WorkspaceScanSummary> scan(ScanPages responses) async {
    pages = responses;
    requests.clear();
    return library.scanEndpoint('nas');
  }

  Future<void> fullScan() async {
    if (priorDepth == null) {
      final seed = await scan(initial);
      expect((seed.succeeded, seed.itemCount), (true, 2));
      return;
    }
    // An older, deeper traversal really had this file in the catalog.
    pages = initial;
    requests.clear();
    final adapter = library.adapterForEndpoint(endpoint) as WebdavMediaSourceAdapter;
    final seed = await adapter.scanToBatches(scanSessionId: 'deep',
        maxDepth: priorDepth);
    expect(requests, initial.map((page) => page.$1));
    expect(seed.completion.mayMarkMissing, isTrue);
    expect(seed.videoCount, 2);
    await repo.catalogTransaction((tx) async {
      for (final series in seed.series) {
        await tx.putSeries(series);
      }
      for (final batch in seed.batches) {
        await tx.applyScanBatch(batch);
      }
      await tx.finishScan(seed.completion);
    });
  }
  await fullScan();
  final b = await repo.readCatalogSnapshot((v) async =>
      (await v.sourceItems()).singleWhere((i) => i.providerItemId == bId));
  await repo.catalogTransaction((tx) => tx.commitProgress(ProgressCommit(
    episode: LogicalEpisodeKey(b.seriesCanonicalId!, b.episodeKey!),
    positionMs: 55000, durationMs: 120000, watchedMs: 35000,
    revision: 1, updatedAt: DateTime.utc(2026, 12, 14),
  )));

  Future<DateTime?> lastScan() => repo.readCatalogSnapshot(
      (v) async => (await v.endpoints()).single.lastScannedAt);

  Future<void> verifyPlayable() async {
    if (preflight == null) return;
    final plan = await library.resolveEpisodePlaybackPlan(
        b.seriesCanonicalId!, b.episodeKey!);
    final candidate = plan!.candidates.single;
    expect(candidate.key, b.key);
    expect(plan.episode!.lastPositionMs, 55000);
    requests.clear();
    pages = preflight;
    final open = await library.adapterForEndpoint(endpoint)!.resolveSource(candidate);
    expect(requests, preflight.map((page) => page.$1));
    expect(Uri.parse(open.uri).path, preflight.last.$1.split(' ').last);
  }

  await verifyPlayable();
  Future<void> check(ScanPages responses, ConnectionStatus? expected,
      int count, {bool incomplete = false, bool? removed}) async {
    final previousScan = await lastScan();
    expect(previousScan, isNotNull);
    final revision = library.catalogRevisionListenable.value;
    final elapsed = Stopwatch()..start();
    final result = await scan(responses);
    elapsed.stop();
    final success = expected == ConnectionStatus.ok;
    final absent = removed ?? (success && count < 2);
    final published = library.catalogRevisionListenable.value;
    final availability = <SourceItemAvailability>[];
    final stamps = <DateTime?>[];
    final direct = <bool?>[];
    final inspectRow = nextDirectPlay != null && responses == next;
    Future<void> verify(bool reopened) => repo.readCatalogSnapshot((v) async {
      final facts = (await v.factsForKeys([b.key])).values.single;
      if (preflight != null && protocol != MediaSourceProtocol.webdav && facts.directPlay == true) {
        expect(facts.etag, matches(RegExp(r'^ms1-[a-f0-9]{64}$')));
      }
      final episode = (await v.episodes(b.seriesCanonicalId!)).single;
      final progress = (episode.lastPositionMs, episode.durationMs,
          episode.watchedMs, episode.revision);
      final stamp = (await v.endpoints()).single.lastScannedAt;
      availability.add(facts.availability);
      stamps.add(stamp);
      direct.add(facts.directPlay);
      if (inspectRow) {
        // ignore: avoid_print
        print('${protocol.name} complete=$success reopened=$reopened B=${facts.availability.name} '
            'direct=${facts.directPlay} progress=$progress');
      }
      if (incomplete) {
        // ignore: avoid_print
        print('${protocol.name} ${requests.length} requests ${elapsed.elapsedMilliseconds}ms '
            'reopened=$reopened B=${facts.availability.name} progress=$progress '
            'advanced=${stamp != previousScan}');
      }
      expect(progress, (55000, 120000, 35000, 1));
      if (addedId != null) {
        final added = (await v.sourceItems()).singleWhere((i) => i.providerItemId == addedId);
        final addedFacts = (await v.factsForKeys([added.key])).values.single;
        expect(addedFacts.directPlay, isFalse);
        expect(addedFacts.availability,
            incomplete ? SourceItemAvailability.available : SourceItemAvailability.missing);
      }
    });
    await verify(false);
    if (incomplete || inspectRow) {
      await library.dispose();
      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      library = connect();
      await verify(true);
    }
    expect(availability, everyElement(absent
        ? SourceItemAvailability.missing : SourceItemAvailability.available));
    if (!success) expect(stamps, everyElement(previousScan));
    if (incomplete) expect(result.message, contains('重试'));
    expect(requests, responses.map((page) => page.$1));
    expect(result.itemCount, success || incomplete ? count : 0);
    expect((result.succeeded, result.cancelled, result.connectionStatus),
        (success, expected == null, expected));
    if (!success) expect(await lastScan(), previousScan);
    expect(published, revision + (success || (incomplete && count > 0) ? 1 : 0));
    if (inspectRow && nextDirectPlay == false) {
      final plan = await library.resolveEpisodePlaybackPlan(b.seriesCanonicalId!, b.episodeKey!);
      expect(plan?.candidates ?? [], isEmpty);
    } else if (!absent) {
      await verifyPlayable();
    }
    if (inspectRow) expect(direct, [nextDirectPlay, nextDirectPlay]);
  }

  await check(next, status, itemCount, incomplete: partial, removed: missing);
  if (priorDepth != null) {
    await fullScan();
    final facts = await repo.readCatalogSnapshot((v) => v.factsForKeys([b.key]));
    expect(facts[b.key]!.availability, SourceItemAvailability.available);
  } else if (itemCount < 2 || partial || nextDirectPlay != null) {
    await check(initial, ConnectionStatus.ok, 2);
  }
}

void main() {
  for (final protocol in [MediaSourceProtocol.emby, MediaSourceProtocol.jellyfin]) {
    const a = {'Id': 'source-alpha', 'Size': 400, 'SupportsDirectPlay': true};
    const b = {'Id': 'source-beta', 'Size': 400, 'SupportsDirectPlay': true};
    const aId = 'source-alpha';
    const bId = 'source-beta';
    const path = '/Videos/I/stream?static=true';
    const wrongAddress = {...a, 'DirectStreamUrl': '$path&MediaSourceId=$bId'};
    for (final (label, current, pinned, resuming, wanted) in [
      ('reordered', [b, a], true, true, aId),
      ('removed', [b], true, true, null),
      ('reordered new open', [b, a], true, false, aId),
      ('refused', [{...a, 'SupportsDirectPlay': false}, b], true, true, null),
      ('duplicate', [a, b, a], true, true, null),
      ('changed size', [{...a, 'Size': 401}], true, true, null),
      ('missing size', [{'Id': aId, 'SupportsDirectPlay': true}], true, true, null),
      ('conflicting URL', [wrongAddress, b], true, true, null),
      ('duplicate query', [{...a, 'DirectStreamUrl': '$path&mediaSourceId=$aId&MediaSourceId=$bId'}], true, true, null),
      ('unbound URL', [{...a, 'DirectStreamUrl': path}, b], true, true, null),
      ('redirected version', [a, b], true, true, null),
      ('same version hop', [a, b], true, true, aId),
      ('second hop change', [a, b], true, true, null),
      ('legacy ambiguous', [b, a], false, true, null),
      ('legacy single', [a], false, true, aId),
      ('legacy one valid', [{...b, 'SupportsDirectPlay': false}, a], false, true, aId),
      ('legacy new open', [b, a], false, false, bId),
    ]) {
      test('$protocol same item revision $label', () async {
        final endpoint = MediaSourceEndpoint(
          endpointId: 'nas', kind: MediaSourceKind.privateCloud, displayName: 'NAS',
          baseUri: Uri.parse('https://nas.example.invalid'), protocol: protocol,
          credentialRef: 'vault:nas',
        );
        final store = MemoryCredentialStore();
        await writeEndpointCredential(store, 'vault:nas', const RemoteCredentialPayload(
          userId: 'viewer', accessToken: 'stub',
        ), endpoint: endpoint);
        final reads = <String?>[];
        final ranges = <(String?, String?)>[];
        http.Client client() => MockClient((request) async {
          if (request.url.path == '/Users/viewer/Items') {
            reads.add(request.url.queryParameters['Ids']);
            return http.Response(jsonEncode({
              'TotalRecordCount': 1,
              'Items': [
                {'Id': 'I', 'Name': 'I', 'Type': 'Movie', 'MediaSources': reads.length <= 2 ? [a, b] : current},
              ],
            }), 200);
          }
          final target = request.url.queryParameters['mediaSourceId'] ?? request.url.queryParameters['MediaSourceId'];
          ranges.add((request.headers['Range'], target));
          if (reads.length == 3 && target == aId && ranges.length == 1 &&
              (label == 'same version hop' || label == 'second hop change')) {
            return http.Response('', 302, headers: {'location': '$path&mediaSourceId=$aId&next=1'});
          }
          if (reads.length == 3 && target == aId &&
              (label == 'redirected version' || label == 'second hop change')) {
            return http.Response('', 302, headers: {'location': '$path&mediaSourceId=$bId'});
          }
          return http.Response('x', 206);
        });
        final adapter = protocol == MediaSourceProtocol.emby
            ? EmbyMediaSourceAdapter(endpoint: endpoint, credentialStore: store, createClient: client)
            : JellyfinMediaSourceAdapter(endpoint: endpoint, credentialStore: store, createClient: client);
        final scan = await adapter.scanToBatches(scanSessionId: 'revisions');
        final row = scan.batches.single.items.single;
        expect(row.facts.directPlay, isTrue);
        final first = await adapter.resolveSource(row.item);
        expect(Uri.parse(first.uri).queryParameters['mediaSourceId'], aId);
        ranges.clear();
        String? actual;
        try {
          final opened = await adapter.resolveSource(
            row.item, expectedFacts: pinned ? row.facts : null, resuming: resuming,
          );
          actual = Uri.parse(opened.uri).queryParameters['mediaSourceId'];
          expect(wanted, isNotNull, reason: 'unexpected Range $ranges');
        } on PlaybackConnectionFailure catch (e) {
          expect(e.report.status, ConnectionStatus.unsupported);
          expect(wanted, isNull);
        }
        // ignore: avoid_print
        print('pinned=$pinned resuming=$resuming requested=$ranges actual=$actual');
        expect(actual, wanted);
        expect(ranges, [
          if (wanted != null) ('bytes=0-0', wanted),
          if (label == 'redirected version' || label == 'same version hop' || label == 'second hop change')
            ('bytes=0-0', aId),
          if (label == 'second hop change') ('bytes=0-0', aId),
        ]);
        expect(reads, [null, 'I', 'I']);
        expect(row.facts.etag, matches(RegExp(r'^ms1-[a-f0-9]{64}$')));
        expect(row.item.locator, isNot(contains(aId)));
      });
    }

    http.Response page(List<String> ids, [int? total]) => http.Response(jsonEncode({
      'Items': [for (final id in ids) {'Id': id, 'Name': id, 'Type': 'Movie'}],
      'TotalRecordCount': ?total,
    }), 200);
    final initial = [('0', page(['A', 'B'], 2))];
    final short = ('0', page(['A'], 2));
    final full = ('0', page(List.filled(200, 'A')));
    void rescan(String name, ScanPages pages, {
      ConnectionStatus? status = ConnectionStatus.ok, int itemCount = 2,
      bool partial = false,
    }) => test('$protocol rescan $name', () => verifyRemoteRescan(
        protocol, 'B', initial, pages, status: status, itemCount: itemCount,
        partial: partial));

    rescan('short then B', [short, ('1', page(['B'], 2))]);
    for (final ids in [<String>[], ['A']]) {
      rescan('stalled $ids', [short, ('1', page(ids, 2))],
          status: ConnectionStatus.protocolError, partial: true, itemCount: 1);
    }
    rescan('later total omitted', [short, ('1', page([]))],
        status: ConnectionStatus.protocolError, partial: true, itemCount: 1);
    rescan('later total shrinks', [short, ('1', page([], 1))],
        status: ConnectionStatus.protocolError, partial: true, itemCount: 1);
    for (final body in [
      '{}', '{"Items":{}}', '{"Items":[null]}', '{"Items":[{"Id":""}]}',
      '{"Items":[],"TotalRecordCount":-1}', '{"Items":[],"TotalRecordCount":0.5}',
    ]) {
      rescan('invalid $body', [('0', http.Response(body, 200))],
          status: ConnectionStatus.protocolError);
    }
    rescan('auth', [('0', http.Response('', 401))], status: ConnectionStatus.authFailed);
    rescan('cancel', [('0', page(['A'], 1))], status: null);
    rescan('no total', [full, ('200', page(['B']))],
        status: ConnectionStatus.protocolError, partial: true);
    rescan('no total repeated page', [full, ('200', full.$2)], itemCount: 1,
        status: ConnectionStatus.protocolError, partial: true);
    rescan('empty', [('0', page([], 0))], itemCount: 0);
    rescan('empty no total', [('0', page([]))], itemCount: 0,
        status: ConnectionStatus.protocolError, partial: true);
    rescan('remove and restore', [('0', page(['A'], 1))], itemCount: 1);
  }

  test('poster 403 is a permission denial, never a login retry', () async {
    final store = MemoryCredentialStore();
    final endpoint = MediaSourceEndpoint(
      endpointId: 'poster', kind: MediaSourceKind.privateCloud,
      displayName: 'Mock server', baseUri: Uri.parse('https://nas.example.invalid'),
      supportsSearch: true, credentialRef: 'vault:poster',
      protocol: MediaSourceProtocol.jellyfin,
    );
    await writeEndpointCredential(store, 'vault:poster', const RemoteCredentialPayload(
      username: 'viewer', password: 'pass', userId: 'viewer', accessToken: 'valid',
    ), endpoint: endpoint);
    final requests = <String>[];
    final adapter = JellyfinMediaSourceAdapter(
      endpoint: endpoint, credentialStore: store,
      createClient: () => MockClient((request) async {
        requests.add(request.method);
        return http.Response('private diagnostic', 403);
      }),
    );
    await expectLater(adapter.fetchPrimaryImageBytes('episode', maxWidth: 240),
        throwsA(isA<PlaybackConnectionFailure>().having(
          (e) => e.report.safeMessage, 'message', '没有访问权限，请检查媒体库授权')));
    expect(requests, ['GET']);
  });

  test('poster 401 refreshes once, retry stays header-only and bounded', () async {
    final store = MemoryCredentialStore();
    final endpoint = MediaSourceEndpoint(
      endpointId: 'poster',
      kind: MediaSourceKind.privateCloud,
      displayName: 'Mock server',
      baseUri: Uri.parse('https://nas.example.invalid'),
      supportsSearch: true,
      credentialRef: 'vault:poster',
      protocol: MediaSourceProtocol.jellyfin,
    );
    await writeEndpointCredential(store, 'vault:poster', const RemoteCredentialPayload(
      username: 'viewer', password: 'pass', userId: 'viewer', accessToken: 'expired-session',
    ), endpoint: endpoint);
    var refreshes = 0;
    final tokens = <String?>[];
    final adapter = JellyfinMediaSourceAdapter(
      endpoint: endpoint,
      credentialStore: store,
      createClient: () => MockClient((request) async {
        if (request.method == 'POST') {
          expect(request.url.path, '/Users/AuthenticateByName');
          expect(request.headers['X-Emby-Token'], isNull);
          refreshes++;
          return http.Response('{"AccessToken":"renewed-$refreshes","User":{"Id":"viewer"}}', 200);
        }
        expect(request.url.path, '/Items/episode/Images/Primary');
        expect(request.url.queryParameters, {'maxWidth': '240'});
        tokens.add(request.headers['X-Emby-Token']);
        return http.Response('poster', tokens.length == 2 ? 200 : 401);
      }),
    );
    expect(await adapter.fetchPrimaryImageBytes('episode', maxWidth: 240), utf8.encode('poster'));
    expect(tokens, ['expired-session', 'renewed-1']);
    await expectLater(adapter.fetchPrimaryImageBytes('episode', maxWidth: 240),
        throwsA(isA<PlaybackConnectionFailure>()));
    expect(tokens, ['expired-session', 'renewed-1', 'renewed-1', 'renewed-2']);
    expect(refreshes, 2);
  });

  group('M2-R06 Strict Direct Play validator (unit & adversarial)', () {
    final baseUri = Uri.parse('https://nas.example.invalid/emby');

    test('rejects static=true when SupportsDirectPlay is false or omitted', () {
      for (final supportsDirectPlay in [false, null]) {
        final result = DirectPlayValidator.evaluateItem(
          baseHttpUri: baseUri,
          itemId: 'ep-1',
          mediaSources: [
            {
              'Id': 'src-1',
              'Container': 'mkv',
              'SupportsDirectPlay': supportsDirectPlay,
              'SupportsDirectStream': true,
              'DirectStreamUrl': '/emby/Videos/ep-1/stream?static=true&mediaSourceId=src-1',
            },
          ],
        );
        expect(result.isValid, isFalse);
        expect(result.rejectionReason, 'supports_direct_play_false');
      }
    });

    test('rejects HLS/transcoding paths, transcode params, and subtitle burn-in even if SupportsDirectPlay=true', () {
      final badUrls = [
        '/emby/Videos/ep-1/master.m3u8?mediaSourceId=src-1',
        '/emby/Videos/ep-1/main.m3u8?static=true',
        '/emby/Videos/ep-1/stream?static=true&VideoCodec=h264',
        '/emby/Videos/ep-1/stream?static=true&AudioCodec=aac',
        '/emby/Videos/ep-1/stream?static=true&TranscodingProtocol=hls',
        '/emby/Videos/ep-1/stream?static=true&MaxStreamingBitrate=8000000',
        '/emby/Videos/ep-1/stream?static=true&SubtitleMethod=Encode',
        '/emby/Videos/ep-1/stream?static=false&mediaSourceId=src-1',
        '/emby/Videos/ep-1/stream?static=true&api_key=leaked-token',
        'http://nas.example.invalid/emby/Videos/ep-1/stream?static=true',
        'https://other.invalid/emby/Videos/ep-1/stream?static=true',
      ];
      for (final url in badUrls) {
        final result = DirectPlayValidator.evaluateItem(
          baseHttpUri: baseUri,
          itemId: 'ep-1',
          mediaSources: [
            {
              'Id': 'src-1',
              'SupportsDirectPlay': true,
              'DirectStreamUrl': url,
            },
          ],
        );
        expect(result.isValid, isFalse, reason: 'Must reject $url');
      }
    });

    test('accepts valid Direct Play and selects valid fallback source over invalid one', () {
      final result = DirectPlayValidator.evaluateItem(
        baseHttpUri: baseUri,
        itemId: 'ep-1',
        mediaSources: [
          {
            'Id': 'bad-src',
            'SupportsDirectPlay': false,
            'DirectStreamUrl': '/emby/Videos/ep-1/stream?static=true',
          },
          {
            'Id': 'good-src',
            'Container': 'mkv',
            'Size': 8192,
            'SupportsDirectPlay': true,
            'DirectStreamUrl': '/Videos/ep-1/stream?static=true&mediaSourceId=good-src',
            'MediaStreams': [
              {'Type': 'Video', 'Width': 1920, 'Height': 1080, 'BitRate': 4000000, 'Index': 0},
              {
                'Type': 'Subtitle',
                'Codec': 'subrip',
                'Language': 'chi',
                'DisplayTitle': '中文 SRT',
                'IsExternal': true,
                'DeliveryMethod': 'External',
                'Index': 2,
              },
            ],
          },
        ],
      );
      expect(result.isValid, isTrue);
      expect(result.mediaSourceId, 'good-src');
      expect(
        result.streamUri.toString(),
        'https://nas.example.invalid/emby/Videos/ep-1/stream?static=true&mediaSourceId=good-src',
      );
      expect(result.videoWidth, 1920);
      expect(result.videoHeight, 1080);
      expect(result.subtitles.single.format, 'srt');
    });
  });

  group('Emby & Jellyfin adapters against live mock_nas.mjs (G5)', () {
    late MockNasHarness nas;
    late String embyUrl;
    late String jellyfinUrl;
    late String username;
    late String password;

    setUpAll(() async {
      nas = await MockNasHarness.spawn();
      final info = await nas.call({'action': 'start'});
      embyUrl = info['embyUrl'] as String;
      jellyfinUrl = info['jellyfinUrl'] as String;
      final creds = info['credentials'] as Map<String, Object?>;
      username = creds['username'] as String;
      password = creds['password'] as String;
    });

    tearDownAll(() async {
      await nas.dispose();
    });

    setUp(() async {
      await nas.call({'action': 'set_fault', 'fault': 'none', 'scope': 'all', 'delayMs': 0});
    });

    for (final brand in ['emby', 'jellyfin']) {
      test('$brand: auth, Views/Items/ProviderIds, Direct Play, subtitles, poster & SQLite scan', () async {
        final isJf = brand == 'jellyfin';
        final credStore = MemoryCredentialStore();
        final ep = MediaSourceEndpoint(
          endpointId: '$brand-nas',
          kind: MediaSourceKind.privateCloud,
          displayName: 'Mock $brand',
          baseUri: Uri.parse(isJf ? jellyfinUrl : embyUrl),
          supportsSearch: true,
          credentialRef: 'vault:$brand',
          protocol: isJf ? MediaSourceProtocol.jellyfin : MediaSourceProtocol.emby,
        );
        await writeEndpointCredential(
          credStore,
          'vault:$brand',
          RemoteCredentialPayload(username: username, password: password),
          endpoint: ep,
        );

        final adapter = isJf
            ? JellyfinMediaSourceAdapter(endpoint: ep, credentialStore: credStore)
            : EmbyMediaSourceAdapter(endpoint: ep, credentialStore: credStore);

        final authReport = await adapter.authenticate();
        expect(authReport.ok, isTrue);

        // Verify token was stored in CredentialStore without leaving credentials in URLs.
        final storedToken = await credStore.withSecret('vault:$brand', (bytes) {
          final cred = RemoteCredentialPayload.fromBytes(bytes);
          return cred.accessToken;
        });
        expect(storedToken, isNotNull);
        expect(storedToken, startsWith('$brand-token-'));

        final conn = await adapter.testConnectionReport();
        expect(conn.ok, isTrue);
        expect(conn.serverName, isJf ? 'Jellyfin' : 'Emby');
        expect(conn.serverVersion, isJf ? '10.9.11' : '4.8.10.0');

        final views = await adapter.discoverViews();
        expect(views.items.map((v) => v.displayTitle), containsAll(['新番动画', '剧场版']));

        final animeView = views.items.firstWhere((v) => v.displayTitle == '新番动画');
        final page1 = await adapter.browse(folderId: animeView.id, limit: 1);
        expect(page1.items, hasLength(1));
        if (!isJf) {
          expect(page1.hasMore, isTrue);
          final page2 = await adapter.browse(
            folderId: animeView.id,
            cursor: page1.nextCursor,
            limit: 1,
          );
          expect(page2.items, hasLength(1));
        }

        final searchRes = await adapter.search('冰之城墙');
        final epItem = searchRes.items.firstWhere(
          (i) => i.metadata['type'] == 'Episode',
        );
        expect(epItem.episodeIdentity?.series.bangumiId, 483677);
        expect(epItem.episodeIdentity?.series.tmdbId, 245001);
        expect(epItem.duration, const Duration(minutes: 24));
        expect(epItem.metadata['directPlay'], 'true');

        final changes = await adapter.listChanges(since: DateTime.utc(2024, 1, 1));
        expect(changes.items, isNotEmpty);

        // Primary poster fetch via header auth.
        final posterBytes = await adapter.fetchPrimaryImageBytes(epItem.id);
        expect(posterBytes, isNotNull);
        expect(posterBytes!.sublist(0, 4), [0x89, 0x50, 0x4e, 0x47]);

        // External subtitle discovery + W2B SecureExternalSubtitleLoader.
        final sourceKey = (endpointId: ep.endpointId, providerItemId: epItem.id);
        final subs = await adapter.listExternalSubtitles(sourceKey);
        expect(subs.single.format, 'ass');
        expect(subs.single.language, 'chi');
        final desc = await adapter.describeSubtitle(sourceKey, subs.single);
        expect(desc.requiresAuthentication, isTrue);

        final tmpDir = await Directory.systemTemp.createTemp('vela-w3b-ms-');
        addTearDown(() => tmpDir.delete(recursive: true));
        final loader = SecureExternalSubtitleLoader(
          dataDir: VelaDataDir.resolve({'LOCALAPPDATA': tmpDir.path}),
        );
        addTearDown(loader.dispose);
        final mounted = <String>[];
        final okSub = await adapter.withSubtitleRequest(
          sourceKey,
          subs.single,
          (uri, headers) {
            expect(uri.queryParameters.containsKey('api_key'), isFalse);
            expect(headers['X-Emby-Token'], storedToken);
            return loader.load(
              generation: 1,
              descriptor: desc,
              current: () => (generation: 1, sourceKey: sourceKey, version: null),
              uri: uri,
              headers: headers,
              mount: (path) async => mounted.add(path),
            );
          },
        );
        expect(okSub, isTrue);
        expect(File(mounted.single).readAsStringSync(), contains('Vela Mock ASS Subtitle'));

        // resolveSource & resolvePlayable return Direct Play URI + auth headers.
        final openReq = await adapter.resolvePlayable(epItem);
        expect(openReq.uri, contains('/Videos/${epItem.id}/stream'));
        expect(openReq.uri, contains('static=true'));
        expect(openReq.uri.contains('api_key'), isFalse);
        expect(openReq.uri.contains(storedToken!), isFalse);
        expect(openReq.headers['X-Emby-Token'], storedToken);
        expect(openReq.headers['Authorization'], startsWith('MediaBrowser '));

        final sourceRef = SourceItemRef(
          endpointId: ep.endpointId,
          providerItemId: epItem.id,
          kind: MediaSourceKind.privateCloud,
        );
        expect((await adapter.resolveSource(sourceRef)).uri, openReq.uri);

        // Scan to SQLite v2.
        final repo = await SqliteLibraryRepository.open(
          VelaDataDir.resolve({'LOCALAPPDATA': tmpDir.path}),
        );
        addTearDown(repo.close);
        final scan = await adapter.scanToBatches(scanSessionId: '$brand-scan-1');
        expect(scan.itemCount, greaterThanOrEqualTo(2));
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(ep);
          for (final s in scan.series) {
            await tx.putSeries(s);
          }
          for (final batch in scan.batches) {
            await tx.applyScanBatch(batch);
          }
          await tx.finishScan(scan.completion);
        });

        await repo.readCatalogSnapshot((v) async {
          final page = await v.querySeries(LibrarySeriesQuery(protocol: ep.protocol));
          expect(page.items, isNotEmpty);
          final items = await v.sourceItems();
          final facts = await v.factsForKeys(items.map((i) => i.key));
          expect(facts.values.every((f) => f.directPlay == true), isTrue);
          final iceSeries = page.items.firstWhere((s) => s.displayTitle == '冰之城墙');
          expect(iceSeries.externalIds['bangumi'], '483677');
          expect(iceSeries.externalIds['tmdb'], '245001');
        });
      });
    }

    test('non-Direct-Play item from server sets directPlay=false and rejects resolveSource', () async {
      final secretToken = 'tok-${base64Url.encode(List.generate(18, (_) => Random.secure().nextInt(256)))}';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/System/Info/Public') {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'Id': 'srv-1',
            'ProductName': 'Jellyfin Server',
            'Version': '10.9.11',
          }));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/Users/u1/Items') {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'Items': [
              {
                'Id': 'transcode-only-1',
                'Name': '第1集',
                'Type': 'Episode',
                'SeriesId': 's1',
                'SeriesName': 'Test Series',
                'IndexNumber': 1,
                'ParentIndexNumber': 1,
                'RunTimeTicks': 14400000000,
                'MediaSources': [
                  {
                    'Id': 'src-bad',
                    'Container': 'mkv',
                    'SupportsDirectPlay': false,
                    'SupportsDirectStream': true,
                    // Adversarial: includes static=true even though SupportsDirectPlay is false!
                    'DirectStreamUrl': '/Videos/transcode-only-1/stream?static=true&mediaSourceId=src-bad',
                    'TranscodingUrl': '/Videos/transcode-only-1/master.m3u8?VideoCodec=h264',
                  },
                ],
              },
            ],
            'TotalRecordCount': 1,
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final credStore = MemoryCredentialStore();
      final ep = MediaSourceEndpoint(
        endpointId: 'jf-transcode',
        kind: MediaSourceKind.privateCloud,
        displayName: 'Transcode Only JF',
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
        credentialRef: 'vault:jf-transcode',
        protocol: MediaSourceProtocol.jellyfin,
      );
      await writeEndpointCredential(
        credStore,
        'vault:jf-transcode',
        RemoteCredentialPayload(accessToken: secretToken, userId: 'u1'),
        endpoint: ep,
      );
      final adapter = JellyfinMediaSourceAdapter(
        endpoint: ep,
        credentialStore: credStore,
      );

      final scan = await adapter.scanToBatches(scanSessionId: 'tc-scan');
      final scannedFacts = scan.batches.single.items.single.facts;
      expect(scannedFacts.directPlay, isFalse);

      final ref = scan.batches.single.items.single.item;
      await expectLater(
        adapter.resolveSource(ref),
        throwsA(isA<PlaybackConnectionFailure>().having(
          (e) => e.report.status, 'status', ConnectionStatus.unsupported,
        )),
      );
    });

    for (final scope in ['emby', 'jellyfin']) {
      test('$scope fault injections (401/500/404/302/slow_bytes/timeout/drop_connection) & sentinel zero-hit', () async {
        final isJf = scope == 'jellyfin';
        final secretPass = 'pw:/?&=${base64Url.encode(List.generate(24, (_) => Random.secure().nextInt(256)))}';
        final sentinels = [
          secretPass,
          base64Encode(utf8.encode('$username:$secretPass')),
          Uri.encodeComponent(secretPass),
        ];

        final credStore = MemoryCredentialStore();
        final ep = MediaSourceEndpoint(
          endpointId: '$scope-faults',
          kind: MediaSourceKind.privateCloud,
          displayName: 'Fault $scope',
          baseUri: Uri.parse(isJf ? jellyfinUrl : embyUrl),
          credentialRef: 'vault:$scope-faults',
          protocol: isJf ? MediaSourceProtocol.jellyfin : MediaSourceProtocol.emby,
        );
        await writeEndpointCredential(
          credStore,
          'vault:$scope-faults',
          RemoteCredentialPayload(username: username, password: password),
          endpoint: ep,
        );
        final adapter = isJf
            ? JellyfinMediaSourceAdapter(endpoint: ep, credentialStore: credStore)
            : EmbyMediaSourceAdapter(endpoint: ep, credentialStore: credStore);
        expect((await adapter.authenticate()).ok, isTrue);
        final ref = SourceItemRef(
          endpointId: ep.endpointId,
          providerItemId: '$scope-ep-ice-1',
          kind: MediaSourceKind.privateCloud,
        );

        // 1. auth_401
        await nas.call({'action': 'set_fault', 'fault': 'auth_401', 'scope': scope});
        expect((await adapter.testConnectionReport()).status, ConnectionStatus.authFailed);

        // 2. http_500
        await nas.call({'action': 'set_fault', 'fault': 'http_500', 'scope': scope});
        expect((await adapter.testConnectionReport()).status, ConnectionStatus.protocolError);

        // 3. missing_404
        await nas.call({'action': 'set_fault', 'fault': 'missing_404', 'scope': scope});
        expect((await adapter.testConnectionReport()).status, ConnectionStatus.notFound);

        // 4. redirect_302 (same-origin) -> resolved safely by SafeRedirectGuard
        await nas.call({'action': 'set_fault', 'fault': 'redirect_302', 'scope': scope});
        final redirOpen = await adapter.resolveSource(ref);
        expect(redirOpen.uri, contains('_redirected=1'));

        // 5. slow_bytes + 6. timeout
        final tightAdapter = isJf
            ? JellyfinMediaSourceAdapter(
                endpoint: ep,
                credentialStore: credStore,
                timeout: const Duration(milliseconds: 120),
              )
            : EmbyMediaSourceAdapter(
                endpoint: ep,
                credentialStore: credStore,
                timeout: const Duration(milliseconds: 120),
              );
        await nas.call({'action': 'set_fault', 'fault': 'slow_bytes', 'scope': scope, 'delayMs': 600});
        expect((await tightAdapter.testConnectionReport()).status, ConnectionStatus.timeout);

        await nas.call({'action': 'set_fault', 'fault': 'timeout', 'scope': scope, 'delayMs': 800});
        expect((await tightAdapter.testConnectionReport()).status, ConnectionStatus.timeout);

        // 7. drop_connection
        await nas.call({'action': 'set_fault', 'fault': 'drop_connection', 'scope': scope});
        expect((await adapter.testConnectionReport()).status, ConnectionStatus.unreachable);

        // Recover
        await nas.call({'action': 'set_fault', 'fault': 'none', 'scope': 'all', 'delayMs': 0});
        expect((await adapter.testConnectionReport()).status, ConnectionStatus.ok);

        if (isJf) return;

        // Sentinel zero-hit on cross-origin 302 with secret token
        final targetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => targetServer.close(force: true));
        final leaked = <bool>[];
        targetServer.listen((req) async {
          leaked.add(
            req.headers.value('x-emby-token') != null ||
                req.headers.value('authorization') != null,
          );
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType('video', 'mp4');
          await req.response.close();
        });

        final originServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => originServer.close(force: true));
        originServer.listen((req) async {
          if (req.uri.path == '/Users/u1/Items') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({
              'Items': [
                {
                  'Id': 'ep-cross',
                  'Name': 'ep',
                  'Type': 'Episode',
                  'MediaSources': [
                    {
                      'Id': 'src-c',
                      'SupportsDirectPlay': true,
                      'DirectStreamUrl': '/Videos/ep-cross/stream?static=true',
                    },
                  ],
                },
              ],
              'TotalRecordCount': 1,
            }));
            await req.response.close();
            return;
          }
          req.response.statusCode = 302;
          req.response.headers.set(
            'location',
            'http://127.0.0.1:${targetServer.port}/stream.mkv?echo=$secretPass',
          );
          await req.response.close();
        });

        final crossEp = MediaSourceEndpoint(
          endpointId: 'emby-cross',
          kind: MediaSourceKind.privateCloud,
          displayName: 'Cross Emby',
          baseUri: Uri.parse('http://127.0.0.1:${originServer.port}'),
          credentialRef: 'vault:emby-cross',
          protocol: MediaSourceProtocol.emby,
        );
        await writeEndpointCredential(
          credStore,
          'vault:emby-cross',
          RemoteCredentialPayload(accessToken: secretPass, userId: 'u1'),
          endpoint: crossEp,
        );
        final crossAdapter = EmbyMediaSourceAdapter(
          endpoint: crossEp,
          credentialStore: credStore,
        );
        late PlaybackConnectionFailure failure;
        try {
          await crossAdapter.resolveSource(
            SourceItemRef(
              endpointId: crossEp.endpointId,
              providerItemId: 'ep-cross',
              kind: MediaSourceKind.privateCloud,
            ),
          );
          fail('Expected PlaybackConnectionFailure');
        } on PlaybackConnectionFailure catch (e) {
          failure = e;
        }
        expect(failure.report.status, ConnectionStatus.redirectedCrossOrigin);
        expect(leaked.every((v) => !v), isTrue);

        final dump = [
          jsonEncode(crossEp.toJson()),
          failure.toString(),
          failure.report.safeMessage,
        ].join('\n');
        for (final s in sentinels) {
          expect(dump.contains(s), isFalse);
        }
      });
    }
  });
}
