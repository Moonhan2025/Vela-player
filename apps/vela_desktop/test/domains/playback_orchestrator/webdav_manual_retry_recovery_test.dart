import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart' show encodeStreamRecentLocator;
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_media_source_adapter.dart';
import 'package:vela_desktop/src/media/remote/webdav/webdav_path.dart';
import 'package:vela_desktop/src/platform/win32_wake_lock.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import '../../stream_session_binding_test.dart' show streamFixtures;

final class _NoWake implements WakeLockBackend {
  @override
  bool setExecutionState(int flags) => true;
}

final _episode = LogicalEpisodeKey('show', 'ep_001');
final _other = LogicalEpisodeKey('show', 'ep_002');
final _dav = MediaSourceEndpoint(
  endpointId: 'dav',
  displayName: 'DAV',
  kind: MediaSourceKind.privateCloud,
  protocol: MediaSourceProtocol.webdav,
  baseUri: Uri.parse('https://dav.invalid/'),
);

SourceItemRef _file(String name, LogicalEpisodeKey episode) => SourceItemRef(
  endpointId: _dav.endpointId,
  providerItemId: WebdavPath.encodeProviderItemId('/$name.mp4'),
  locator: _dav.baseUri.resolve('$name.mp4').toString(),
  kind: _dav.kind,
  seriesCanonicalId: episode.resolvedSeriesId,
  episodeKey: episode.episodeKey,
);

final _a = _file('a', _episode);
final _b = _file('b', _episode);
final _c = _file('c', _episode);
final _d = _file('d', _other);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late VelaPlayerController controller;
  late SqliteLibraryRepository repo;
  late MultiSourceTestBackend backend;
  final gets = <String>[];
  final offline = <String?>{};
  late Completer<void> entered, release;
  late bool holdNextGet, incompleteScan;
  late int listings;

  Future<void> seed(List<SourceItemRef> sources) async {
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) async {
      await tx.putEndpoint(_dav);
      await tx.putSeries(
        LibrarySeriesRecord(canonicalId: 'show', displayTitle: 'Show', createdAt: now, updatedAt: now),
      );
      await tx.applyScanBatch(
        LibraryScanBatch(
          endpointId: _dav.endpointId,
          scanSessionId: 'initial',
          items: [
            for (final item in sources)
              (
                item: item,
                facts: SourceItemFacts(
                  sourceKey: item.key,
                  availability: SourceItemAvailability.available,
                  directPlay: true,
                  container: 'mp4',
                ),
                metadata: EpisodeMetadataPatch(
                  seriesCanonicalId: 'show',
                  episodeKey: item.episodeKey!,
                  title: item.episodeKey!,
                  seasonNumber: 1,
                  episodeNumber: item == _d ? 2 : 1,
                  durationMs: 1440000,
                ),
              ),
          ],
        ),
      );
    });
  }

  var sameTimeline = false;
  setUp(() async {
    sameTimeline = false;
    gets.clear();
    offline.clear();
    entered = Completer<void>();
    release = Completer<void>();
    holdNextGet = incompleteScan = false;
    listings = 0;
    final root = await Directory.systemTemp.createTemp('vela-dav-retry-');
    addTearDown(() => root.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    backend = MultiSourceTestBackend();
    http.Client client() => MockClient((request) async {
      if (request.method == 'PROPFIND') {
        listings++;
        final status = incompleteScan ? 403 : 200;
        return http.Response(
          '<multistatus xmlns="DAV:"><response><href>/</href><propstat>'
          '<prop><resourcetype><collection/></resourcetype></prop>'
          '<status>HTTP/1.1 $status DAV</status></propstat></response></multistatus>',
          207,
        );
      }
      if (request.method != 'GET' || request.headers['range'] != 'bytes=0-0') {
        return http.Response('', 400);
      }
      final uri = request.url.toString();
      gets.add(uri);
      final reject = offline.contains(uri);
      if (holdNextGet) {
        holdNextGet = false;
        entered.complete();
        await release.future;
      }
      return reject
          ? http.Response('', 503)
          : http.Response.bytes(
              [1],
              206,
              headers: {'content-type': 'video/mp4', 'content-range': 'bytes 0-0/660823'},
            );
    });
    controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      streamIdentityResolver: (key, source, facts) => sameTimeline && key == _episode
          ? StreamIdentity(
              episode: key,
              sourceKey: source.key,
              timeline: StreamTimelineEvidence(fingerprint: 'episode-1', trackId: 'main', trusted: true),
            )
          : null,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      settingsStore: AppSettingsStore(
        stateFilePath: p.join(root.path, 'settings.json'),
        persistToDisk: false,
      ),
      historyStore: LocalWatchHistoryStore(
        stateFilePath: p.join(root.path, 'history.json'),
        persistToDisk: false,
      ),
      catalogRepository: repo,
      dataDir: data,
      credentialStore: MemoryCredentialStore(),
      wakeLock: Win32WakeLock(backend: _NoWake()),
      enableLocalFontProbe: false,
      remoteAdapterFactory: (endpoint, store) =>
          WebdavMediaSourceAdapter(endpoint: endpoint, credentialStore: store, createClient: client),
      bangumiSearchClient: HttpBangumiSearchClient(
        client: MockClient((request) async {
          if (request.url.path == '/v0/episodes') {
            entered.complete();
            await release.future;
          }
          return http.Response('offline', 404);
        }),
      ),
    );
    addTearDown(controller.dispose);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    await controller.initialize();
  });

  Future<MultiSourcePlaybackResult> play({SourceItemRef? preferred, int? start}) => controller
      .openLogicalEpisode(_episode, preferredSource: preferred, startPositionMs: start, showToast: false);

  test('WebDAV open failure after preflight gives a safe retry action', () async {
    await seed([_a]);
    backend.failOpenByUri[_a.locator!] = StateError('internal diagnostic');
    final failure = await controller.openLogicalEpisode(_episode, showToast: true);
    expect(failure.outcome, MultiSourcePlaybackOutcome.failed);
    expect(failure.connectionStatus, ConnectionStatus.unknown);
    expect(failure.message, '请检查 WebDAV 文件是否可读，确认连接后重试');
    expect(controller.activeToast?.subtitle, failure.message);
    expect(gets, [_a.locator]);
    expect(backend.openRequests, hasLength(1));
    backend.failOpenByUri.clear();
    final retry = await play();
    expect(retry.outcome, MultiSourcePlaybackOutcome.playing);
    expect(retry.activeSource?.key, _a.key);
    expect(backend.openRequests.map((request) => request.uri), [_a.locator, _a.locator]);
    expect(gets, [_a.locator, _a.locator]);
  });

  test('WebDAV preflight refusal keeps its specific reason', () async {
    await seed([_a]);
    offline.add(_a.locator);
    final failure = await controller.openLogicalEpisode(_episode, showToast: true);
    expect(failure.connectionStatus, ConnectionStatus.protocolError);
    expect(failure.message, ConnectionStatus.protocolError.safeMessage);
    expect(controller.activeToast?.subtitle, failure.message);
    expect(backend.openRequests, isEmpty);
  });

  test('WebDAV fallback cannot replace an earlier specific error with a generic retry hint', () async {
    await seed([_a, _b]);
    offline.add(_a.locator);
    backend.failOpenByUri[_b.locator!] = StateError('internal diagnostic');
    final failure = await play(preferred: _a);
    expect(gets, [_a.locator, _b.locator]);
    expect(backend.openRequests.single.uri, _b.locator);
    expect(failure.connectionStatus, ConnectionStatus.protocolError);
    expect(failure.message, ConnectionStatus.protocolError.safeMessage);
  });

  Future<void> transientFailure() async {
    await seed([_a]);
    offline.add(_a.locator);
    final first = await play();
    expect(first.outcome, MultiSourcePlaybackOutcome.failed);
    expect(first.connectionStatus, ConnectionStatus.protocolError);
    expect(gets, [_a.locator]);
    expect(backend.openRequests, isEmpty);
    offline.clear();
  }

  void expectRecovered(MultiSourcePlaybackResult result) {
    expect(result.outcome, MultiSourcePlaybackOutcome.playing);
    expect(result.activeSource?.key, _a.key);
    expect(gets, [_a.locator, _a.locator]);
    expect(backend.openRequests.single.uri, _a.locator);
    expect(controller.localQueueSnapshot().entries.single.logicalEpisodeKey, _episode);
    expect(controller.multiSourcePlayback.activeSessionNotifier.value!.failedSources, isEmpty);
  }

  for (final (name, start, preferred) in [
    ('01 primary action', null, null),
    ('02 same episode from start', 0, null),
    ('03 explicit version', null, _a),
  ]) {
    test('$name retries the same WebDAV item after 503', () async {
      await transientFailure();
      expectRecovered(await play(start: start, preferred: preferred));
      await controller.closeCurrentMedia();
      expect(controller.localQueueSnapshot().entries, isEmpty);
      expect(backend.currentState.status, PlaybackStatus.idle);
      expect(gets, hasLength(2));
    });
  }

  test('04 persistent 503 costs one GET per tap and none on auto-next', () async {
    await transientFailure();
    offline.add(_a.locator);
    for (var count = 2; count <= 4; count++) {
      expect((await play()).connectionStatus, ConnectionStatus.protocolError);
      final automatic = await controller.multiSourcePlayback.openLocalEpisode(_episode, automatic: true);
      expect(automatic.outcome, MultiSourcePlaybackOutcome.unavailable);
      await pumpEventQueue();
      expect(gets, List.filled(count, _a.locator));
      expect(backend.openRequests, isEmpty);
    }
  });

  test('05 automatic preferred selection cannot revive a failed source', () async {
    await transientFailure();
    controller.multiSourcePlayback.clearFailedSources(_other);
    final result = await controller.multiSourcePlayback.openLogicalEpisode(
      _episode,
      automatic: true,
      preferredSource: _a,
    );
    expect(result.outcome, MultiSourcePlaybackOutcome.unavailable);
    expect(gets, [_a.locator]);
    expect(backend.openRequests, isEmpty);
  });

  test('06 single-source mid-play error does not retry until a new tap', () async {
    await seed([_a]);
    expect((await play()).activeSource?.key, _a.key);
    await controller.multiSourcePlayback.onPlaybackState(
      controller.streamPlaybackSession.generation,
      PlaybackState(status: PlaybackStatus.error, currentUri: _a.locator),
    );
    await streamFixtures.wait(() => controller.activeToast?.title == '暂无可用片源');
    expect(gets, [_a.locator]);
    expect(backend.openRequests.single.uri, _a.locator);
    expect((await play()).activeSource?.key, _a.key);
    expect(gets, [_a.locator, _a.locator]);
    expect(backend.openRequests.map((r) => r.uri), gets);
  });

  test('06 mid-play error excludes the failed version and opens its sibling once', () async {
    await seed([_a, _b]);
    expect((await play(preferred: _a)).activeSource?.key, _a.key);
    final multi = controller.multiSourcePlayback;
    await multi.onPlaybackState(
      controller.streamPlaybackSession.generation,
      PlaybackState(status: PlaybackStatus.error, currentUri: _a.locator),
    );
    await streamFixtures.wait(() => multi.activeSessionNotifier.value?.activeSource.key == _b.key);
    expect(multi.activeSessionNotifier.value!.failedSources, {_a.key});
    expect(gets, [_a.locator, _b.locator]);
    expect(backend.openRequests.map((r) => r.uri), gets);
  });

  for (final preflight in [true, false]) {
    test('locked selection never substitutes a sibling (preflight=$preflight)', () async {
      await seed([_a, _b]);
      if (preflight) offline.add(_a.locator);
      final result = await controller.openLogicalEpisode(_episode, preferredSource: _a, lockSource: true);
      if (preflight) {
        expect(result.outcome, MultiSourcePlaybackOutcome.failed);
        expect(backend.openRequests, isEmpty);
      } else {
        expect(result.activeSource?.key, _a.key);
        await controller.multiSourcePlayback.onPlaybackState(
          controller.streamPlaybackSession.generation,
          PlaybackState(status: PlaybackStatus.error, currentUri: _a.locator),
        );
        await streamFixtures.wait(() => backend.openRequests.length > 1 ||
            controller.activeToast?.title == '所选版本播放失败，请重新选择来源');
        expect(backend.openRequests.single.uri, _a.locator);
      }
      expect(gets, [_a.locator]);
      expect((await play(preferred: _b)).activeSource?.key, _b.key);
    });
  }

  test('07 ordinary play keeps a healthy alternative ahead of a failed source', () async {
    await seed([_a, _b]);
    offline.add(_a.locator);
    expect((await play(preferred: _a)).activeSource?.key, _b.key);
    offline.clear();
    expect((await play()).activeSource?.key, _b.key);
    expect(gets, [_a.locator, _b.locator, _b.locator]);
    expect(controller.multiSourcePlayback.activeSessionNotifier.value!.failedSources, {_a.key});
  });

  test('08 ordinary retry with two failed versions grants exactly one preflight', () async {
    await seed([_a, _b]);
    offline.addAll([_a.locator, _b.locator]);
    expect((await play(preferred: _a)).outcome, MultiSourcePlaybackOutcome.failed);
    expect(gets, [_a.locator, _b.locator]);
    expect((await play()).connectionStatus, ConnectionStatus.protocolError);
    expect(gets, [_a.locator, _b.locator, _a.locator]);
    offline.clear();
    expect((await play()).activeSource?.key, _a.key);
    expect(controller.multiSourcePlayback.activeSessionNotifier.value!.failedSources, {_b.key});
    expect(backend.openRequests.single.uri, _a.locator);
  });

  test('08 preferred retry preserves other failures and a usable fallback', () async {
    await seed([_a, _b, _c]);
    offline.addAll([_a.locator, _b.locator, _c.locator]);
    expect((await play(preferred: _a)).outcome, MultiSourcePlaybackOutcome.failed);
    expect(gets, unorderedEquals([_a.locator, _b.locator, _c.locator]));
    offline.clear();
    expect((await play(preferred: _c)).activeSource?.key, _c.key);
    expect(controller.multiSourcePlayback.activeSessionNotifier.value!.failedSources, {_a.key, _b.key});
    offline.add(_a.locator);
    expect((await play(preferred: _a)).activeSource?.key, _c.key);
    expect(gets.skip(3), [_c.locator, _a.locator, _c.locator]);
    expect(controller.multiSourcePlayback.activeSessionNotifier.value!.failedSources, {_a.key, _b.key});
  });

  test('09 manual recovery leaves the other episode quarantined', () async {
    await seed([_a, _d]);
    offline.addAll([_a.locator, _d.locator]);
    expect((await controller.openLogicalEpisode(_other)).outcome, MultiSourcePlaybackOutcome.failed);
    expect((await play()).outcome, MultiSourcePlaybackOutcome.failed);
    offline.clear();
    expect((await play()).activeSource?.key, _a.key);
    expect(controller.localQueueSnapshot().entries.single.logicalEpisodeKey, _episode);
    final next = await controller.multiSourcePlayback.openLogicalEpisode(_other, automatic: true);
    expect(next.outcome, MultiSourcePlaybackOutcome.unavailable);
    expect(gets, [_d.locator, _a.locator, _a.locator]);
  });

  for (final denied in [true, false]) {
    test('10 stale ${denied ? 503 : 206} cannot replace a newer selection', () async {
      await seed([_a, _d]);
      if (denied) offline.add(_a.locator);
      holdNextGet = true;
      final old = play();
      await entered.future.timeout(const Duration(seconds: 5));
      final current = await controller.openLogicalEpisode(_other);
      expect(current.activeSource?.key, _d.key);
      final generation = controller.streamPlaybackSession.generation;
      release.complete();
      expect((await old).outcome, MultiSourcePlaybackOutcome.cancelled);
      expect(controller.streamPlaybackSession.generation, generation);
      expect(controller.localQueueSnapshot().current?.logicalEpisodeKey, _other);
      expect(backend.openRequests.single.uri, _d.locator);
      offline.clear();
      final next = await controller.multiSourcePlayback.openLocalEpisode(_episode, automatic: true);
      expect(next.activeSource?.key, _a.key);
      expect(gets, [_a.locator, _d.locator, _a.locator]);
    });
  }

  for (final close in [false, true]) {
    test('11 ${close ? "close" : "cancel"} revokes a pending retry before 206', () async {
      await transientFailure();
      holdNextGet = true;
      final pending = play();
      await entered.future.timeout(const Duration(seconds: 5));
      if (close) {
        await controller.closeCurrentMedia();
      } else {
        controller.cancelPendingStreamPlay();
      }
      release.complete();
      expect((await pending).outcome, MultiSourcePlaybackOutcome.cancelled);
      final automatic = await controller.multiSourcePlayback.openLocalEpisode(_episode, automatic: true);
      expect(automatic.outcome, MultiSourcePlaybackOutcome.unavailable);
      expect(gets, [_a.locator, _a.locator]);
      expect(backend.openRequests, isEmpty);
      expect(controller.currentItem, isNull);
      expect(controller.localQueueSnapshot().entries, isEmpty);
    });
  }

  test('12 a manual retry owns playback over an older online recent preload', () async {
    await transientFailure();
    final rule = streamFixtures.rule(name: 'Alpha', host: 'alpha');
    final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
    expect(
      await binding.writeRuleSnapshot(
        StreamRuleBindingSnapshot(
          rules: [StreamRuleStoredRule(document: rule.document, enabled: true, compiled: rule)],
        ).toJsonString(),
      ),
      isTrue,
    );
    final old = controller.openRecentEntry(
      RecentWatchEntry(
        locator: encodeStreamRecentLocator(LogicalEpisodeKey('bangumi:8', 'bangumi:8:ep:801')),
        episodeKey: 'bangumi:8:ep:801',
        displayTitle: 'Show 1',
        episodeNumber: 1,
        bangumiSubjectId: 8,
        lastPosition: Duration.zero,
        duration: const Duration(minutes: 24),
        lastOpenedAt: DateTime.utc(2026),
      ),
    );
    await entered.future.timeout(const Duration(seconds: 5));
    final current = await play();
    expectRecovered(current);
    final session = controller.streamPlaybackSession;
    final generation = session.generation;
    final attempt = session.streamSessionBinding.attempt;
    final toast = controller.activeToast;
    release.complete();
    await old;
    expect(session.generation, generation);
    expect(session.streamSessionBinding.attempt, attempt);
    expect(controller.activeToast, same(toast));
    expect(controller.playbackState.currentUri, _a.locator);
    expectRecovered(current);
  });

  test('13 incomplete 207 preserves the same catalog item for a manual retry', () async {
    await transientFailure();
    incompleteScan = true;
    final scan = await controller.workspaceLibrary.scanEndpoint(_dav.endpointId);
    expect(listings, 1);
    expect(scan.succeeded, isFalse);
    expect(scan.connectionStatus, ConnectionStatus.protocolError);
    final facts = await repo.readCatalogSnapshot((v) => v.factsForKeys([_a.key]));
    expect(facts[_a.key]?.availability, SourceItemAvailability.available);
    incompleteScan = false;
    final automatic = await controller.multiSourcePlayback.openLocalEpisode(_episode, automatic: true);
    expect(automatic.outcome, MultiSourcePlaybackOutcome.unavailable);
    expectRecovered(await play());
  });

  Future<void> startDav(List<SourceItemRef> sources) async {
    backend.defaultDuration = const Duration(seconds: 30);
    await seed(sources);
    expect((await play(preferred: _a)).activeSource?.key, _a.key);
  }

  void emit(PlaybackStatus status, int ms, {int duration = 30000}) {
    backend.emitState(PlaybackState(
      status: status,
      currentUri: _a.locator,
      position: Duration(milliseconds: ms),
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      duration: Duration(milliseconds: duration),
    ));
  }

  test('WebDAV short EOF cannot complete a watched episode or latch a trailing pause', () async {
    await startDav([_a]);
    emit(PlaybackStatus.playing, 2400);
    await Future<void>.delayed(const Duration(milliseconds: 750));
    emit(PlaybackStatus.playing, 3166);
    expect(controller.multiSourcePlayback.isCurrentWatchEligible, isTrue);
    emit(PlaybackStatus.completed, 3166);
    final status = controller.playbackState.status;
    emit(PlaybackStatus.paused, 3166);
    await controller.closeCurrentMedia();
    final row = await repo.readCatalogSnapshot((v) async => (await v.episodes('show')).single);
    expect(row.completed, isFalse);
    expect(row.lastPositionMs, 3166);
    expect(status, PlaybackStatus.error);
    expect(gets, [_a.locator]);
  });

  test('WebDAV short EOF changes source once and ignores late old events', () async {
    sameTimeline = true;
    await startDav([_a, _b, _d]);
    emit(PlaybackStatus.playing, 3166);
    emit(PlaybackStatus.completed, 3166);
    expect(controller.playbackState.status, PlaybackStatus.error);
    emit(PlaybackStatus.completed, 3166);
    await streamFixtures.wait(() => backend.openRequests.length == 2);
    emit(PlaybackStatus.completed, 29916);
    expect(gets, [_a.locator, _b.locator]);
    expect(backend.openRequests.last.startPosition.inMilliseconds, 3166);
    expect(controller.playbackState.status, isNot(PlaybackStatus.completed));
  });

  test('WebDAV short EOF keeps an unverified alternative on its own timeline', () async {
    await startDav([_a, _b]);
    emit(PlaybackStatus.playing, 3166);
    emit(PlaybackStatus.completed, 3166);
    await streamFixtures.wait(() => backend.openRequests.length == 2);
    expect(gets, [_a.locator, _b.locator]);
    expect(backend.openRequests.last.startPosition, Duration.zero);
  });

  test('WebDAV natural tail with a cleared duration still completes', () async {
    await startDav([_a]);
    emit(PlaybackStatus.playing, 29100);
    await Future<void>.delayed(const Duration(milliseconds: 820));
    emit(PlaybackStatus.playing, 29916);
    emit(PlaybackStatus.completed, 29916, duration: 0);
    expect(controller.playbackState.status, PlaybackStatus.completed);
    await controller.closeCurrentMedia();
    final row = await repo.readCatalogSnapshot((v) async => (await v.episodes('show')).single);
    expect(row.completed, isTrue);
    expect(gets, [_a.locator]);
  });
}
