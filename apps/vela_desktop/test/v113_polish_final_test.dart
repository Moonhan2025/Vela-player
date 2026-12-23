import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'danmaku_session_b_test.dart' show SessionTestClient;
import 'stream_session_binding_test.dart' show streamFixtures;

void main() {
  test('Bangumi defaults to a 15s per-request limit', () {
    final client = HttpBangumiSearchClient();
    addTearDown(client.close);
    expect(client.timeout, const Duration(seconds: 15));
    expect(client.timeout, greaterThan(const Duration(seconds: 5)));
    expect(client.timeout, lessThanOrEqualTo(const Duration(seconds: 15)));
  });

  test('connectivity accepts a 6s response unless given a shorter timeout', () async {
    const items = '[{"id":1,"name":"Show"}]';
    final httpClient = MockClient((request) async {
      await Future<void>.delayed(const Duration(seconds: 6));
      if (request.url.path == '/v0/episodes') {
        return http.Response('{"total":1,"data":[{"id":1,"subject_id":12,"type":0,"sort":1,"name":"Show"}]}', 200);
      }
      return http.Response(request.method == 'POST'
          ? '{"total":1,"data":$items}'
          : '[{"weekday":{"id":1},"items":$items}]', 200);
    });
    addTearDown(httpClient.close);
    const limit = Duration(milliseconds: 50);
    final client = HttpBangumiSearchClient(client: httpClient);
    final fast = HttpBangumiSearchClient(client: httpClient, timeout: limit);
    final normal = client.testConnectivity();
    for (final short in await Future.wait([
      client.testConnectivity(timeout: limit),
      fast.testConnectivity(),
    ])) {
      expect(short.ok, isFalse);
      expect(short.errorMessage, contains('超时'));
    }
    expect((await normal).ok, isTrue);
  });

  for (final recovery in [false, true]) {
    test('untrusted match saves only episode 03, cold recovery=$recovery', () async {
      final h = await streamFixtures.start();
      addTearDown(h.close);
      final disk = DiskDanmakuBindingStore(repository: h.repo);
      await disk.load();
      final archive = FileOfflineDanmakuArchive(h.repo);
      final client = SessionTestClient()
        ..trusted = false
        ..missingSupplement = true
        ..posterHintUrl = 'https://example.invalid/poster.jpg';
      addTearDown(client.dispose);
      if (recovery) client.recovery = Completer();
      final pipeline = VelaDanmakuPipeline(
        sidecarClient: client,
        offlineArchive: archive,
        userDanmakuDir: h.root.path,
      );
      addTearDown(pipeline.dispose);
      const key = DanmakuBindingKey(mediaCanonicalId: 'series', episodeKey: 's01e03');
      const identity = MediaEpisodeIdentity(
        series: MediaIdentity(canonicalId: 'series', title: '莉可丽丝'),
        episodeKey: 's01e03', episodeIndex: 3, episodeNumber: 3,
      );
      final item = MediaItem(
        id: 'ep3', providerId: 'local', kind: MediaSourceKind.localFile,
        locator: '${h.root.path}/莉可丽丝 - 03.mkv', displayTitle: '莉可丽丝',
        episodeIdentity: identity,
      );
      final video = PlaybackState(status: PlaybackStatus.playing,
          currentUri: item.locator, duration: const Duration(minutes: 24));
      final toasts = <(String, VelaToastKind)>[];
      final posters = <String>[];
      final session = DanmakuSessionCoordinator(
        danmakuPipeline: pipeline,
        mediaProvider: ControlCenterFakeMediaProvider(),
        bindingCache: disk,
        autoLoad: DanmakuAutoLoadCoordinator(
          bindingCache: disk,
          budgets: DanmakuLoadBudgetConfig(sidecarReadyBudget: recovery
              ? const Duration(milliseconds: 150) : const Duration(seconds: 5)),
        ),
        persistToDisk: false,
        readSession: () => (generation: 1, item: item, identity: identity,
            playback: video, visible: true),
        readDisplayInfo: (_, _) => null,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onChanged: () {},
        rememberMatchedPoster: (_, url) => posters.add(url),
        publishToast: (text, {subtitle, kind = VelaToastKind.info}) =>
            toasts.add((text, kind)),
      );
      addTearDown(session.dispose);
      session.attach();
      session.onMediaOpening();
      session.loadForCurrent(item, 1);
      session.onPlaybackSample(video);
      if (recovery) {
        // The first readiness probe is still pending when recovery starts.
        await client.matching.future.timeout(const Duration(seconds: 3));
        expect(client.ensures, greaterThanOrEqualTo(2));
        client.recovery!.complete(client.result(103));
        client.coldStart.complete(true);
      }
      await streamFixtures.wait(() => pipeline.totalMergedCount == 14 && toasts.isNotEmpty);
      expect(toasts, [('弹幕加载成功 · 共 14 条', VelaToastKind.success)]);
      expect(posters, isEmpty);
      await streamFixtures.wait(() => disk.confirmed(key) != null);
      await disk.flush();
      final reloaded = DiskDanmakuBindingStore(repository: h.repo);
      await reloaded.load();
      expect(reloaded.confirmed(key)?.episodeId, recovery ? 103 : 101);
      expect(reloaded.confirmed(key)?.isManual, isFalse);
      expect(reloaded.seriesLength, 0);
      for (var i = 0; i < 100 && (await archive.list(key)).isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final entry = (await archive.list(key)).single;
      expect(entry.commentCount, 14);
      expect(await archive.read(entry), isNotEmpty);
      final refresh = await session.refreshCurrentDanmaku();
      expect(refresh.failed, isFalse);
      await disk.flush();
      await reloaded.reload();
      expect(reloaded.confirmed(key)?.episodeId, recovery ? 103 : 101);
      expect(reloaded.seriesLength, 0);
      final updated = (await archive.list(key)).single;
      expect(updated.commentCount, 20);
      expect(await archive.read(updated), isNotEmpty);
    });
  }
}
