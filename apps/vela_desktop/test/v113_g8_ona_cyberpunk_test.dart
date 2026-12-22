import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'v113_danmu_partial_trust_test.dart' show cyber, probe;
import 'v113_rt3_fix_b_test.dart' show Rt3MockSidecar, json;

const _web = '$cyber(2022)【WEB】from animeko';
const _episode = '【animeko】第3话 犯罪高手';
const _tv = '$cyber(2022)【TV动画】from dandan';

void main() {
  for (final partial in [false, true]) {
    Rt3MockSidecar sidecar() {
      final client = Rt3MockSidecar(
        baseEndpoint: 'http://localhost',
        launcherPath: 'managed',
        parentEnvironmentOverride: const {},
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/search/anime')) {
            return json({
              if (partial) ...{
                'partial': true,
                'timedOutSources': ['youku', 'iqiyi', 'dandan'],
              },
              'animes': [
                {'animeId': 1, 'animeTitle': _web, 'episodeCount': 10, 'typeDescription': 'WEB'},
              ],
            });
          }
          if (path.endsWith('/bangumi/1')) {
            return json({'bangumi': {
              'animeTitle': _web,
              'typeDescription': 'WEB',
              'episodes': [
                for (var n = 1; n <= 10; n++)
                  {'episodeId': 100 + n, 'episodeNumber': n,
                    'episodeTitle': n == 3 ? _episode : '【animeko】第$n话'},
              ],
            }});
          }
          expect(path, endsWith('/comment/103'));
          return json({'comments': [
            for (var i = 0; i < 19; i++)
              {'p': '${i * 70},1,16777215', 'm': 'comment-$i'},
          ]});
        }),
      );
      addTearDown(client.dispose);
      return client;
    }

    test('G8 Cyberpunk episode 03, 19 comments, partial=$partial', () async {
      final client = sidecar();
      final run = DanmuMatchRun();
      final hit = await client.matchAndFetch(
        execution: run,
        sourceId: 'danmu_api',
        fileName: '$cyber (2022) - 03.mp4',
        fallbackTitle: cyber,
        fallbackEpisodeNumber: 3,
        videoDurationSeconds: 1440,
        context: DanmuSearchContext([cyber], year: 2022),
      );
      expect(hit?.label, '$_web · $_episode');
      expect(hit?.quality?.effectiveCount, 19);
      expect(run.incompleteSearch, partial);
      expect(hit?.trusted, isTrue);
      if (partial) expect(hit, isNot(isA<VerifiedSeriesMatch>()));
    });

    test('G8 local playback binds and archives episode 03, partial=$partial', () async {
      final h = await streamFixtures.start();
      addTearDown(h.close);
      final disk = DiskDanmakuBindingStore(repository: h.repo);
      await disk.load();
      final archive = FileOfflineDanmakuArchive(h.repo);
      final pipeline = VelaDanmakuPipeline(sidecarClient: sidecar(),
          offlineArchive: archive, userDanmakuDir: h.root.path);
      addTearDown(pipeline.dispose);
      const key = DanmakuBindingKey(mediaCanonicalId: 'bangumi:309311', episodeKey: 's01e03');
      const identity = MediaEpisodeIdentity(episodeKey: 's01e03', episodeIndex: 3,
          episodeNumber: 3, series: MediaIdentity(canonicalId: 'bangumi:309311',
              title: cyber, bangumiId: 309311));
      final item = MediaItem(id: 'ep3', providerId: 'local', kind: MediaSourceKind.localFile,
          locator: '${h.root.path}/$cyber (2022) - 03.mp4', displayTitle: cyber,
          episodeIdentity: identity, metadata: const {'year': '2022'});
      final video = PlaybackState(status: PlaybackStatus.playing, currentUri: item.locator,
          duration: const Duration(seconds: 1440));
      final toasts = <String>[];
      final session = DanmakuSessionCoordinator(
        danmakuPipeline: pipeline, mediaProvider: ControlCenterFakeMediaProvider(),
        bindingCache: disk, persistToDisk: false,
        readSession: () => (generation: 1, item: item, identity: identity, playback: video, visible: true),
        readDisplayInfo: (_, _) => null, readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {}, onChanged: () {},
        publishToast: (text, {subtitle, Object? kind}) => toasts.add(text),
      );
      addTearDown(session.dispose);
      session.attach();
      session.onMediaOpening();
      session.loadForCurrent(item, 1);
      session.onPlaybackSample(video);
      await streamFixtures.wait(() => pipeline.totalMergedCount == 19);
      await streamFixtures.wait(() => disk.length == 1);
      await disk.flush();
      final reloaded = DiskDanmakuBindingStore(repository: h.repo);
      await reloaded.load();
      expect(reloaded.confirmed(key)?.episodeId, 103);
      if (partial) expect(reloaded.seriesLength, 0);
      for (var i = 0; i < 100 && (await archive.list(key)).isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((await archive.list(key)).single.commentCount, 19);
      expect(toasts.join(), contains('弹幕加载成功'));
      expect(toasts.join(), isNot(contains('待确认')));
    });
  }

  test('G8 trusts the dandan 跑者 alias when animeko times out', () async {
    const title = '赛博朋克：边缘跑者(2022)【网络放送】from dandan';
    const episode = '【dandan】第3话 犯罪高手';
    DanmuSearchContext local({String? original}) => DanmakuSessionCoordinator.streamTitles(MediaItem(
      id: 'ep3', providerId: 'local', kind: MediaSourceKind.localFile,
      locator: '$cyber - 03.mp4', displayTitle: cyber,
      metadata: {'year': '2022', 'originalTitle': ?original},
    ));
    const english = 'Cyberpunk: Edgerunners';
    expect(local(original: english).originalTitle, english);
    final context = local();
    expect(context.title, cyber);
    expect(context.aliases.first, cyber);
    final run = DanmuMatchRun();
    final hit = await probe([title], title: context.title, context: context,
        timeouts: ['animeko'], run: run, lengths: {1: 10}, labels: {1: episode});
    expect(run.incompleteSearch, isTrue);
    expect(hit?.label, '$title · $episode');
    expect(hit?.episodeId, 103);
    expect(hit?.trusted, isTrue);
    expect(hit, isNot(isA<VerifiedSeriesMatch>()));
    expect((await probe([title], context: context, timeouts: ['dandan']))?.trusted, isNot(true));
  });

  test('B1 animeko with independent timeout and unrelated dandan hits', () async {
    final hit = await probe([
      _web,
      for (var i = 0; i < 25; i++) '其他作品$i(2019)【TV动画】from dandan',
    ], counts: {1: 19}, labels: {1: _episode}, timeouts: ['renren']);
    expect(hit?.label, '$_web · $_episode');
    expect(hit?.trusted, isTrue);
    expect(hit, isNot(isA<VerifiedSeriesMatch>()));
  });

  test('B1 animeko still requires attributable failure and exact identity', () async {
    for (final result in [
      await probe([_web], timeouts: ['animeko']),
      await probe([_web], timeouts: ['unknown']),
      await probe([_web], timeouts: ['youku'], year: null),
      await probe([_web], timeouts: ['youku'], labels: {1: '第4话'}),
      await probe([_web], timeouts: ['youku'], counts: {1: 0}),
      await probe([_web], timeouts: ['youku'], custom: true),
      await probe([_web, _tv], timeouts: ['youku']),
    ]) {
      expect(result?.trusted, isNot(true));
    }
  });

  test('B1 excludes non-core feeds', () async {
    for (final feed in ['renren', 'youku', 'iqiyi', 'tencent', 'mgtv']) {
      final hit = await probe([_web.replaceFirst('animeko', feed)], timeouts: ['dandan']);
      expect(hit?.trusted, isFalse, reason: feed);
    }
  });

  for (final tag in ['WEB', '网络放送', 'ONA']) {
    test('bare title accepts $tag but explicit TV conflicts both ways', () async {
      final raw = _web.replaceFirst('WEB', tag);
      for (final (a, b) in [(cyber, raw), (raw, cyber), (_web, raw)]) {
        expect(DanmuSearchTerms.sameQualifiers(a, b), isTrue);
      }
      for (final (a, b) in [(_tv, raw), (raw, _tv)]) {
        expect(DanmuSearchTerms.sameQualifiers(a, b), isFalse);
        expect(DanmuSearchTerms.detailEditionAgrees(a, b), isFalse);
      }
      expect(DanmuSearchTerms.detailEditionAgrees(raw, '', episodeTitle: '第3话【TV动画】'), isFalse);
      expect(DanmuSearchTerms.detailEditionAgrees(_tv, '', episodeTitle: '第3话【$tag】'), isFalse);
      expect(DanmuSearchTerms.detailEditionAgrees(raw, '', detailType: 'TV动画'), isFalse);
      expect(DanmuSearchTerms.detailEditionAgrees(_tv, '', detailType: '【$tag】'), isFalse);
      expect(DanmuSearchTerms.detailEditionAgrees(raw, _web), isTrue);
      expect((await probe([raw], timeouts: ['youku']))?.trusted, isTrue);
    });
  }

  test('other serialized ONA also qualifies', () async {
    final hit = await probe(['历物语(2016)【WEB】from animeko'], title: '历物语', year: 2016);
    expect(hit?.trusted, isTrue);
  });

  test('undated presentation fallback cannot bypass ONA conflicts', () async {
    for (final raw in ['$cyber BD版【WEB】', '$cyber【WEB】【TV动画】', '$cyber【WEB-DL】']) {
      final hit = await probe(['$raw from animeko'], year: null);
      expect(hit?.trusted, isNot(true), reason: raw);
    }
  });

  test('release, cut and language labels remain strict on ONA', () async {
    for (final tag in ['WEB-DL', 'WebRip', '网络版', '网路版', 'BD版', 'Blu-ray',
      'DVD', '英配版', '国语版', '无修版', '导演剪辑版']) {
      final other = _web.replaceFirst('WEB', tag);
      for (final title in [cyber, _tv, _web]) {
        expect(DanmuSearchTerms.sameQualifiers(title, other), isFalse, reason: tag);
      }
      expect(DanmuSearchTerms.detailEditionAgrees(_web, other), isFalse, reason: tag);
      expect(DanmuSearchTerms.detailEditionAgrees(_web, '', episodeTitle: '$_episode【$tag】'),
          isFalse, reason: tag);
      final mixed = _web.replaceFirst('【WEB】', '【WEB】【$tag】');
      expect((await probe([mixed]))?.trusted, isNot(true), reason: tag);
    }
  });
}
