import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';

import 'fixtures/loopback.dart';
import 'fixtures/episode_catalog.dart' show root;

const key = 'bangumi:12';
const primary = MetadataSourceTier.bangumiPrimary;
const next = MetadataSourceTier.bangumiNext;
const cache = MetadataSourceTier.localCache;
const offline = MetadataSourceTier.bangumiDataOffline;
const stream = MetadataSourceTier.streamSourceFallback;

MediaItem item(String id, {String provider = 'source'}) => MediaItem(
  id: id,
  providerId: provider,
  kind: MediaSourceKind.localFile,
  displayTitle: 'Show $id',
  locator: 'episode-$id',
);

final class Viewer {
  Viewer(MetadataChain chain, {bool fresh = false}) {
    if (!fresh) {
      cached = const MetadataPatch(key, 'cached', cover: 'poster');
      progress = const Duration(seconds: 32);
      days.add('last sync');
    }
    session = OfflineSession(
      key: key,
      chain: chain,
      snapshot: () => (progress: progress, manualTitle: manual, cached: cached),
      commit: (p) {
        writes++;
        cached = p;
      },
      queue: () => PlaybackQueue(
        entries: [for (final i in chapters) PlaybackQueueEntry(item: i)],
        currentIndex: active,
      ),
      calendar: () => days,
      searchIndex: (q) =>
          fresh ? [] : [chapters.first, item('3', provider: 'index')],
      searchSource: (q) => chapters.where((e) => e.displayTitle.contains(q)),
      open: (action) {
        opened.add(action);
        active = chapters.indexOf(action.item);
      },
      startDanmaku: danmaku.add,
    );
  }
  late final OfflineSession session;
  final days = <String>[];
  final chapters = [item('1'), item('2')];
  int active = 0, writes = 0;
  final opened = <ChapterAction>[];
  final danmaku = <MediaItem>[];
  MetadataPatch? cached;
  Duration progress = Duration.zero;
  String? manual;
}

void main() {
  late Loopback server;
  late HttpBangumiSearchClient client;
  late BangumiDiscoveryCache disk;
  late BangumiDiscoveryStore store;
  late VelaNetworkSettingsStore settings;
  late File data;
  setUp(() async {
    final old = VelaNetworkSettingsStore.instance;
    settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
    );
    addTearDown(() => VelaNetworkSettingsStore.instance = old);
    final dir = await Directory.systemTemp.createTemp('vela_matrix_');
    addTearDown(() => dir.delete(recursive: true));
    disk = BangumiDiscoveryCache(
      directory: Directory.fromUri(dir.uri.resolve('feeds/')),
    );
    data = File.fromUri(dir.uri.resolve('data.json'));
    server = await Loopback.start();
    addTearDown(server.shutdown);
    client = HttpBangumiSearchClient(
      client: server,
      fallback: BangumiDataFallbackClient(
        cache: data,
        download: () => fail('No schedule updater'),
      ),
    );
    addTearDown(client.close);
    store = BangumiDiscoveryStore(client: client, diskCache: disk);
  });

  Future<void> waiting() =>
      server.waiting.future.timeout(const Duration(seconds: 3));
  Future<void> cancelled() =>
      server.cancelled.future.timeout(const Duration(seconds: 3));

  const warm = '{"total":1,"data":[{"id":12,"type":2,"name":"Warm"}]}';
  for (final fault in [
    '{"success":false,"total":0,"data":[]}',
    '{"error":"maintenance","total":1,"data":[{"id":13,"type":2,"name":"Bad"}]}',
    '<html>under maintenance</html>',
  ]) {
    test('popular HTTP 200 preserves offline snapshot on $fault', () async {
      var body = warm;
      final source = HttpBangumiSearchClient(
        client: MockClient(
          (_) async => http.Response(
            body,
            200,
            headers: {
              'content-type': body.startsWith('<')
                  ? 'text/html'
                  : 'application/json',
            },
          ),
        ),
      );
      addTearDown(source.close);
      final feeds = BangumiDiscoveryStore(client: source, diskCache: disk);
      final before = (await feeds.refreshPopular()).snapshot!;
      expect(before.value.items.single.id, 12);
      final file = disk.directory.listSync().whereType<File>().singleWhere(
        (file) => file.path.endsWith('.json'),
      );
      final bytes = await file.readAsBytes();
      final reports = <BangumiFetchStatus>[];
      final previous = BangumiDiscoveryStore.onFeed;
      addTearDown(() => BangumiDiscoveryStore.onFeed = previous);
      BangumiDiscoveryStore.onFeed = (status, _, _) => reports.add(status);
      body = fault;
      final result = await feeds.refreshPopular(forceRefresh: true);
      expect(reports, [BangumiFetchStatus.failed]);
      expect(result.preservedPrevious, isTrue);
      expect(feeds.readPopular(), same(before));
      expect(await file.readAsBytes(), bytes);
    });
  }

  test('search accepts a legitimate empty HTTP 200 page', () async {
    final source = HttpBangumiSearchClient(
      client: MockClient(
        (_) async => http.Response(
          '{"total":0,"data":[]}',
          200,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    addTearDown(source.close);
    final feeds = BangumiDiscoveryStore(client: source, diskCache: disk);
    final result = await feeds.refreshSearchPage('Missing');
    expect(result.status, BangumiFetchStatus.complete);
    expect(result.snapshot!.value.items, isEmpty);
  });

  test('01 HTTP failures yield to Next once, never follow redirects', () async {
    final chain = client.metadataChain(store: store);
    for (final failure in [Fault.down, Fault.redirect]) {
      server.faults.addAll([failure, Fault.ok]);
      final result = await chain.lookup(key);
      expect(result.source, next);
      expect(result.patch!.title, 'Updated');
      expect(result.attempts[1], (
        tier: primary,
        failure: MetadataFailure.http,
      ));
      expect(
        server.requests.sublist(server.requests.length - 2).map((u) => u.path),
        ['/v0/subjects/12', '/p1/subjects/12'],
      );
    }
    expect(server.received, [Fault.down, Fault.ok, Fault.redirect, Fault.ok]);
    expect(server.requests, hasLength(4));
  });

  test('02 cache, offline data and source are read-only local tiers', () async {
    server.faults.addAll([Fault.down, Fault.down]);
    await data.writeAsString(
      jsonEncode({
        'items': [
          {
            'title': 'Archive',
            'sites': [
              {'site': 'bangumi', 'id': '12'},
            ],
          },
        ],
      }),
    );
    final chain = client.metadataChain(
      store: store,
      secondary: (_, _) => fail('secondary must not run'),
      source: (k) => MetadataPatch(k, 'local'),
    );
    expect((await chain.lookup(key)).source, offline);
    expect((await chain.lookup(key, offline: true)).patch!.title, 'Archive');
    expect((await chain.lookup('13', offline: true)).source, stream);
    disk.rememberSubjects([
      const BangumiSubjectCandidate(id: 12, name: 'Warm', nameCn: ''),
    ]);
    final hit = await chain.lookup(key);
    expect(hit.source, cache);
    expect(hit.patch!.title, 'Warm');
    final s = Viewer(chain).session..lostNetwork();
    expect(s.calendarSnapshot, ['last sync']);
    expect(s.search('Show').map((e) => e.id), ['1', '2', '3']);
    expect(s.poster(fileExists: true, cdnFailed: true), PosterMode.cached);
    expect(
      s.poster(fileExists: false, cdnFailed: true),
      PosterMode.placeholder,
    );
    expect(server.received, [Fault.down, Fault.down]);
  });

  test('03 resolver failure yields to a TCP Next response', () async {
    server.faults.addAll([Fault.dns, Fault.ok]);
    final result = await client.metadataChain(store: store).lookup(key);
    expect(result.source, next);
    expect(result.attempts[1].failure, MetadataFailure.dns);
    expect(server.received, [Fault.ok]);
  });

  test(
    '04 TLS fault and HTTP loss reach installed secondary only once',
    () async {
      server.faults.addAll([Fault.tls, Fault.down]);
      var reads = 0;
      final chain = client.metadataChain(
        store: store,
        secondary: (k, abort) async {
          reads++;
          return MetadataPatch(k, 'Secondary');
        },
      );
      final result = await chain.lookup(key);
      expect(result.attempts[1].failure, MetadataFailure.tls);
      expect(result.source, MetadataSourceTier.secondaryMetadata);
      expect(server.received, [Fault.down]);
      expect(reads, 1);
    },
  );

  test(
    '05 two-second timeout aborts actual IO without gating playback',
    () async {
      server.faults.addAll([Fault.slow, Fault.down]);
      final v = Viewer(client.metadataChain(store: store));
      final work = v.session.recover();
      await waiting();
      v.session.resume();
      v.session.loadDanmaku();
      v.session.autoNext();
      expect(v.opened.first.position, const Duration(seconds: 32));
      expect(v.danmaku.single.id, '1');
      expect(v.opened.last.item.id, '2');
      final result = await work;
      expect(result.attempts.first.failure, MetadataFailure.timeout);
      expect(result.attempts.last.failure, MetadataFailure.http);
      await cancelled();
      server.release.complete();
      expect(server.received, [Fault.slow, Fault.down]);
      expect(v.writes, 0);
      expect(v.session.phase, ConnectionPhase.online);
    },
  );

  test('06 disconnect during request preserves chapter and progress', () async {
    server.faults.addAll([Fault.cut, Fault.down]);
    final v = Viewer(client.metadataChain(store: store));
    v.session.select(1);
    final work = v.session.recover();
    await waiting();
    v.progress = const Duration(seconds: 84);
    server.release.complete();
    expect((await work).attempts.first.failure, MetadataFailure.disconnected);
    v.session.lostNetwork();
    expect(v.active, 1);
    expect(v.progress.inSeconds, 84);
    expect(v.session.detailTitle, 'cached');
    expect(v.writes, 0);
  });

  test(
    '07 pseudo-200, wrong IDs/keys and malformed fields cannot poison caches',
    () async {
      final chain = client.metadataChain(store: store);
      final v = Viewer(chain);
      for (final fault in [
        Fault.envelope,
        Fault.html,
        Fault.badMime,
        Fault.wrongId,
        Fault.wrongKey,
        Fault.blank,
        Fault.wrongType,
        Fault.malformed,
      ]) {
        server.faults.addAll([fault, fault]);
        final result = await v.session.recover();
        expect(result.attempts.map((a) => a.failure), [
          MetadataFailure.invalid,
          MetadataFailure.invalid,
        ], reason: fault.name);
        expect(v.cached!.title, 'cached');
        expect(v.writes, 0);
        expect((await chain.lookup(key, offline: true)).patch, isNull);
      }
      expect(server.requests, hasLength(16));
      expect((await disk.stats()).entryCount, 0);
    },
  );

  test(
    '08 fresh install can still use the source when both APIs fail',
    () async {
      server.faults.addAll([Fault.down, Fault.down]);
      final chain = client.metadataChain(
        store: store,
        source: (k) => MetadataPatch(k, 'source'),
      );
      final v = Viewer(chain, fresh: true);
      final work = chain.lookup(key);
      final s = v.session;
      expect(s.search('Show'), hasLength(2));
      s.select(1);
      expect(v.opened.single.item.id, '2');
      expect(s.missingMetadata, isTrue);
      expect(s.detailTitle, 'Show 2');
      expect(s.calendarSnapshot, isEmpty);
      expect((await work).source, stream);
      expect(v.writes, 0);
    },
  );

  test(
    '09 concurrent recovery fills only missing fields from the latest snapshot',
    () async {
      server.faults.add(Fault.slow);
      final v = Viewer(client.metadataChain(store: store));
      v.session.lostNetwork();
      final a = v.session.recover();
      final b = v.session.recover();
      await waiting();
      expect(v.session.phase, ConnectionPhase.recovering);
      v.manual = 'custom';
      v.progress = const Duration(seconds: 93);
      v.cached = const MetadataPatch(
        key,
        'edited',
        cover: 'poster2',
        synopsis: ' ',
      );
      server.release.complete();
      await Future.wait([a, b]);
      expect(v.writes, 1);
      expect(server.received, [Fault.slow]);
      expect(v.cached!.title, 'edited');
      expect(v.cached!.synopsis, 'New detail');
      expect(v.cached!.cover, 'poster2');
      expect(v.session.detailTitle, 'custom');
      expect(v.progress.inSeconds, 93);
      expect(v.session.phase, ConnectionPhase.online);
      server.faults.add(Fault.ok);
      await v.session.recover();
      expect(v.writes, 1);
      v.session.lostNetwork();
      expect(v.session.phase, ConnectionPhase.offline);
    },
  );

  test(
    '10 second network loss aborts the old flight, no retry or late write',
    () async {
      server.faults.add(Fault.slow);
      final v = Viewer(client.metadataChain(store: store));
      v.session.lostNetwork();
      final work = v.session.recover();
      await waiting();
      v.session.lostNetwork();
      expect((await work).attempts.single.failure, MetadataFailure.cancelled);
      await cancelled();
      server.release.complete();
      expect(v.session.phase, ConnectionPhase.offline);
      expect(v.writes, 0);
      expect(server.requests, hasLength(1));
    },
  );

  test('disconnect cancels the HTTP body subscription after headers', () async {
    server.faults.add(Fault.partialBody);
    final v = Viewer(client.metadataChain(store: store));
    final work = v.session.recover();
    await server.readingBody.future.timeout(const Duration(seconds: 3));
    v.session.lostNetwork();
    expect((await work).attempts.single.failure, MetadataFailure.cancelled);
    await cancelled();
    server.release.complete();
    expect(v.writes, 0);
    expect(server.requests, hasLength(1));
  });

  test('custom origin never dispatches Next or a secondary provider', () async {
    await settings.setBangumiBaseUrl(root);
    server.faults.add(Fault.down);
    final chain = client.metadataChain(
      store: store,
      secondary: (_, _) => fail('custom origin cannot escape its policy'),
    );
    final result = await chain.refresh(key, (_) => fail('unexpected write'));
    expect(result.attempts.single, (
      tier: primary,
      failure: MetadataFailure.http,
    ));
    expect(server.requests.single, Uri.parse('$root/v0/subjects/12'));
  });

  test(
    'malformed subject IDs cannot reach the transport or secondary',
    () async {
      final chain = client.metadataChain(
        store: store,
        secondary: (_, _) => fail('bad key reached third party'),
      );
      for (final invalid in ['0', '012', 'bangumi:-1', 'folder/video.mkv']) {
        final result = await chain.refresh(
          invalid,
          (_) => fail('unexpected write'),
        );
        expect(
          result.attempts.map((a) => a.failure),
          everyElement(MetadataFailure.invalid),
        );
      }
      expect(server.requests, isEmpty);
    },
  );

  test(
    'detail cache is isolated by revision and never stores error responses',
    () async {
      server.faults.addAll([
        Fault.blank,
        Fault.wrongKey,
        Fault.envelope,
        Fault.ok,
      ]);
      final stop = Completer<void>();
      addTearDown(stop.complete);
      for (var i = 0; i < 3; i++) {
        expect(
          await client.fetchSubjectDetail(12, abortTrigger: stop.future),
          isNull,
        );
        expect(server.requests, hasLength(i + 1));
      }
      expect(
        (await client.fetchSubjectDetail(12, abortTrigger: stop.future))?.name,
        'Updated',
      );
      final chain = client.metadataChain(store: store);
      expect((await chain.lookup(key, offline: true)).source, cache);
      await settings.setProxyMode(VelaProxyMode.direct);
      expect(
        (await client.metadataChain(store: store).lookup(key, offline: true))
            .patch,
        isNull,
      );
      expect(server.requests, hasLength(4));
    },
  );

  for (final dispose in [false, true]) {
    test(
      dispose
          ? 'client disposal interrupts recovery'
          : 'policy changes abort and invalidate the chain',
      () async {
        server.faults.add(Fault.slow);
        final chain = client.metadataChain(store: store);
        final writes = <MetadataPatch>[];
        final work = chain.refresh(key, writes.add);
        await waiting();
        if (dispose) {
          client.close();
        } else {
          await settings.setProxyMode(VelaProxyMode.direct);
        }
        expect((await work).attempts.first.failure, MetadataFailure.cancelled);
        await cancelled();
        server.release.complete();
        expect((await chain.lookup(key)).patch, isNull);
        expect(server.requests, hasLength(1));
        expect(writes, isEmpty);
      },
    );
  }

  test(
    'episode reader uses actual external ID and one existing route',
    () async {
      server.faults.addAll([Fault.down, Fault.episodes]);
      final chain = client.metadataChain(store: store, episodes: true);
      final hit = await chain.lookup('bangumi:12:episode:99');
      expect(hit.patch!.title, 'Opening');
      expect(server.requests.map((uri) => uri.path), [
        '/p1/subjects/12/episodes',
        '/v0/episodes',
      ]);
      expect(
        (await chain.lookup('bangumi:12:episode:1', offline: true)).patch,
        isNull,
      );
      expect(server.requests, hasLength(2));
    },
  );
}
