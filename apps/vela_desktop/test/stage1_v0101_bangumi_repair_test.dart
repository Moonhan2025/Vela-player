import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/home_shelf_cover_coordinator.dart';

import 'control_center_ui_test.dart';

const _mygoFile =
    '[Nekomoe kissaten&VCB-Studio] BanG Dream! It’s MyGO!!!!! [08][Ma10p_1080p][x265_flac].mkv';
const _aveFile =
    '[Up to 21°C] BanG Dream! Ave Mujica - 04 (Baha 1920x1080 AVC AAC MP4) [16982E4A].mp4';
const _mygo = "BanG Dream! It's MyGO!!!!!";
const _ave = 'BanG Dream! Ave Mujica';
const _merged = 'BanG Dream! MyGO!!!!! // Ave Mujica';
final _now = DateTime.utc(2026, 1, 1);

RecentWatchEntry _entry(
  String file, {
  int? id,
  String? title,
  String? coverUrl,
  int order = 0,
}) => RecentWatchEntry(
  locator: file,
  displayTitle: file,
  episodeKey: 'episode:$file',
  lastPosition: const Duration(minutes: 4),
  duration: const Duration(minutes: 24),
  lastOpenedAt: _now.add(Duration(seconds: order)),
  bangumiSubjectId: id,
  bangumiChineseTitle: title,
  bangumiCoverUrl: coverUrl,
);

Map<String, Object?> _subject(
  int id,
  String title, {
  List<String> aliases = const [],
}) => {
  'id': id,
  'type': 2,
  'name': title,
  'name_cn': title,
  'aliases': aliases,
  'images': {'common': 'https://cover.example/$id.jpg'},
};

http.Response _json(Object data) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
http.Response _search(List<Object> subjects) => _json({'data': subjects});
String _keyword(http.Request request) =>
    (jsonDecode(request.body) as Map<String, dynamic>)['keyword'] as String;

class _Controller extends VelaPlayerController {
  _Controller(LocalWatchHistoryStore history, HttpBangumiSearchClient client)
    : super(
        runtimeConfig: kTestRuntimeConfig,
        historyStore: history,
        bangumiSearchClient: client,
        titleMatcher: BangumiTitleMatcher(
          client: client,
          overrideStore: history,
          minRequestInterval: Duration.zero,
        ),
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
      );

  bool visible = false;

  @override
  bool get mediaVisible => visible;
}

class _CoverCache extends RecentThumbCache {
  _CoverCache(this.onCover);

  final FutureOr<void> Function(String) onCover;

  @override
  Future<File?> ensureRemoteCover(String key, String coverUrl) async {
    await onCover(coverUrl);
    return File('$key.jpg');
  }

  @override
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout,
  }) async => const {};
}

class _Context extends Fake implements BuildContext {}

({HomeShelfCoverCoordinator coordinator, _Controller controller}) _home(
  LocalWatchHistoryStore history,
  MockClientHandler respond, {
  FutureOr<void> Function(String)? onCover,
  DateTime Function()? clock,
}) {
  final client = MockClient(respond);
  final controller = _Controller(
    history,
    HttpBangumiSearchClient(client: client),
  );
  final cache = _CoverCache(onCover ?? (_) {});
  final coordinator = HomeShelfCoverCoordinator(
    readController: () => controller,
    readCache: () => cache,
    readLibmpvPath: () => null,
    readContext: _Context.new,
    isMounted: () => true,
    clock: clock,
  );
  addTearDown(client.close);
  addTearDown(controller.dispose);
  addTearDown(coordinator.dispose);
  return (coordinator: coordinator, controller: controller);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('T05 T18 sweep ignores online records and still inspects local files', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final entry = RecentWatchEntry(
      locator: 'vela-stream://bangumi%3A568244/bangumi%3A568244%3Aep%3A1738550',
      episodeKey: 'bangumi:568244:ep:1738550',
      displayTitle: '最后一册', bangumiChineseTitle: '药屋少女的呢喃 第三季',
      bangumiSubjectId: 568244, episodeNumber: 52,
      lastPosition: const Duration(minutes: 4),
      duration: const Duration(minutes: 24), lastOpenedAt: _now,
    );
    await history.upsert(entry);
    await history.upsert(_entry(_mygoFile));
    final requests = <String>[];
    final home = _home(history, (request) async {
      requests.add(request.url.path);
      return request.method == 'GET'
          ? _json(_subject(568244, '药屋少女的呢喃 第三季'))
          : _search([_subject(17981, _mygo)]);
    });
    await home.coordinator.backfillHomeCovers();
    expect(history.findByLocator(entry.locator)!.toJson(), entry.toJson());
    expect(history.findByLocator(_mygoFile)!.bangumiSubjectId, 17981);
    expect(requests, ['/v0/search/subjects']);
    expect(await home.controller.resolveRecentDisplayInfo(entry), isNull);
    expect(requests, hasLength(1));
  });

  test('a temporary API error can heal in the same home session', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final entry = _entry(_mygoFile);
    await history.upsert(entry);
    var now = _now;
    var offline = true;
    final home = _home(history, (_) async => offline
        ? http.Response('', 503)
        : _search([_subject(17981, _mygo)]), clock: () => now);
    await home.coordinator.backfillHomeCovers();
    expect(history.findByLocator(entry.locator)!.failureReason, 'bangumi_search_failed');
    offline = false;
    now = now.add(const Duration(seconds: 35));
    await home.coordinator.backfillHomeCovers();
    expect(history.findByLocator(entry.locator)!.bangumiSubjectId, 17981);
  });

  test(
    'repairs MyGO 17981 and Ave Mujica 548133 with single-work covers',
    () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final mygo = _entry(_mygoFile, id: 17981, order: 1);
      final ave = _entry(
        _aveFile,
        id: 548133,
        title: _merged,
        coverUrl: 'https://cover.example/548133.jpg',
      );
      await history.upsert(mygo);
      await history.upsert(ave);
      final requests = <String>[];
      final covers = <String>[];
      final home = _home(history, (request) async {
        if (request.method == 'GET') {
          requests.add(request.url.path);
          expect(request.followRedirects, isFalse);
          return http.Response(
            '',
            302,
            headers: {'location': '/v0/subjects/3281'},
          );
        }
        final keyword = _keyword(request);
        requests.add(keyword);
        if (keyword == "It's MyGO!") {
          expect(history.findByLocator(mygo.locator)!.bangumiSubjectId, isNull);
          return _search([_subject(17981, _mygo), _subject(428735, _mygo)]);
        }
        expect(history.findByLocator(ave.locator)!.bangumiSubjectId, isNull);
        return _search([
          _subject(548133, _merged, aliases: [_ave]),
          _subject(428735, _mygo),
          _subject(454684, _ave),
        ]);
      }, onCover: covers.add);

      await home.coordinator.backfillHomeCovers();

      expect(requests, ['/v0/subjects/17981', "It's MyGO!", 'Ave Mujica']);
      expect(covers, [
        'https://cover.example/428735.jpg',
        'https://cover.example/454684.jpg',
      ]);
      expect(history.findByLocator(mygo.locator)!.bangumiSubjectId, 428735);
      expect(history.findByLocator(ave.locator)!.bangumiSubjectId, 454684);
      expect(
        home.controller.homeShelf.entries.map((entry) => entry.homeTitle),
        [_mygo, _ave],
      );
    },
  );

  test('a late playback write cannot restore a retired binding or lose its screenshot', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final entry = _entry(_mygoFile, id: 17981);
    await history.upsert(entry);
    final home = _home(
      history,
      (request) async => request.method == 'GET'
          ? http.Response('', 302, headers: {'location': '/v0/subjects/3281'})
          : _search([_subject(428735, _mygo)]),
    );
    await home.coordinator.backfillHomeCovers();
    expect(history.findByLocator(entry.locator)!.bangumiSubjectId, 428735);

    await history.updateRecentMetadata(
      entry.locator,
      expectedThumbnailSourceKey: entry.thumbnailSourceKey,
      bangumiSubjectId: 17981,
      bangumiChineseTitle: 'Obsolete',
      thumbnailKey: 'screenshot',
    );

    final repaired = history.findByLocator(entry.locator)!;
    expect(repaired.bangumiSubjectId, 428735);
    expect(repaired.bangumiChineseTitle, _mygo);
    expect(repaired.thumbnailKey, 'screenshot');
    expect(repaired.lastPosition, entry.lastPosition);
  });

  test(
    'manual title set during search stays primary after the cover is repaired',
    () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final entry = _entry(_mygoFile);
      await history.upsert(entry);
      final started = Completer<void>();
      final response = Completer<http.Response>();
      final home = _home(history, (_) {
        started.complete();
        return response.future;
      });

      final backfill = home.coordinator.backfillHomeCovers();
      await started.future;
      await history.setManualTitle(entry.episodeKey, 'My personal title');
      response.complete(_search([_subject(428735, _mygo)]));
      await backfill;

      final repaired = home.controller.homeShelf.entries.single;
      expect(repaired.homeTitle, 'My personal title');
      expect(repaired.bangumiCoverUrl, 'https://cover.example/428735.jpg');
      expect(history.getManualTitle(entry.episodeKey), 'My personal title');
    },
  );

  test('quick return from playback resumes the queue and discards the cancelled write', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final first = _entry(_mygoFile, order: 1);
    final second = _entry(_aveFile);
    await history.upsert(first);
    await history.upsert(second);
    final started = Completer<void>();
    final response = Completer<http.Response>();
    final calls = <String>[];
    final home = _home(history, (request) {
      calls.add(_keyword(request));
      if (calls.length == 1) {
        started.complete();
        return response.future;
      }
      return Future.value(_search([_subject(454684, _ave)]));
    });

    final backfill = home.coordinator.backfillHomeCovers();
    await started.future;
    home.controller.visible = true;
    home.coordinator.syncRecentCover(wasMediaVisible: false);
    home.controller.visible = false;
    final resumed = home.coordinator.backfillHomeCovers();
    response.complete(_search([_subject(428735, _mygo)]));
    await Future.wait([backfill, resumed]);

    expect(calls, ["BanG Dream! It's MyGO!", _ave]);
    expect(history.findByLocator(first.locator)!.bangumiSubjectId, isNull);
    expect(history.findByLocator(first.locator)!.failureReason, isNull);
    expect(history.findByLocator(second.locator)!.bangumiSubjectId, 454684);
  });

  test(
    'a completed cover cannot overwrite a concurrently replaced binding',
    () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final entry = _entry(_mygoFile);
      await history.upsert(entry);
      final started = Completer<void>();
      final finish = Completer<void>();
      final home = _home(
        history,
        (_) async => _search([_subject(428735, _mygo)]),
        onCover: (_) {
          started.complete();
          return finish.future;
        },
      );
      final backfill = home.coordinator.backfillHomeCovers();
      await started.future;
      await history.updateRecentMetadata(
        entry.locator,
        bangumiSubjectId: 12345,
        bangumiChineseTitle: 'Concurrent title',
        bangumiCoverUrl: 'https://cover.example/12345.jpg',
        thumbnailKey: 'screenshot',
      );
      finish.complete();
      await backfill;

      final latest = history.findByLocator(entry.locator)!;
      expect(latest.bangumiSubjectId, 12345);
      expect(latest.bangumiCoverUrl, 'https://cover.example/12345.jpg');
      expect(latest.thumbnailKey, 'screenshot');
      expect(home.coordinator.thumbnails.value, isEmpty);
    },
  );

  test(
    'inspects both series when their old binding collapses them into one card',
    () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      await history.upsert(
        _entry(_mygoFile, id: 548133, title: _merged, order: 1),
      );
      await history.upsert(_entry(_aveFile, id: 548133, title: _merged));
      final home = _home(history, (request) async {
        final keyword = _keyword(request);
        return _search([
          if (keyword == 'Ave Mujica')
            _subject(454684, _ave)
          else
            _subject(428735, _mygo),
        ]);
      });
      expect(home.controller.homeShelf.entries, hasLength(1));

      await home.coordinator.backfillHomeCovers();

      expect(history.findByLocator(_mygoFile)!.bangumiSubjectId, 428735);
      expect(history.findByLocator(_aveFile)!.bangumiSubjectId, 454684);
      expect(home.controller.homeShelf.entries, hasLength(2));
    },
  );

  test(
    'legacy entries round-trip and malformed optional fields preserve progress',
    () async {
      final sandbox = await Directory.systemTemp.createTemp('vela_v0101_bgm_');
      addTearDown(() => sandbox.delete(recursive: true));
      final file = File(p.join(sandbox.path, 'vela_state.json'));
      final legacy = _entry(_aveFile, id: 454684, title: _ave);
      final damaged = _entry(_mygoFile).toJson()
        ..addAll({
          'partialHash16Mb': ['bad'],
          'episodeNumber': {'bad': 'value'},
          'failureReason': 41,
          'nextRetryAt': 'not a date',
          'retryCount': false,
          'rejectedBangumiSubjectId': -1,
        });
      await file.writeAsString(
        jsonEncode({
          'recent': [legacy.toJson(), damaged],
        }),
      );
      final history = LocalWatchHistoryStore(stateFilePath: file.path);
      await history.load();
      expect(history.findByLocator(legacy.locator)!.toJson(), legacy.toJson());
      final recovered = history.findByLocator(_mygoFile)!;
      expect(recovered.lastPosition, legacy.lastPosition);
      expect(recovered.failureReason, isNull);
      expect(recovered.nextRetryAt, isNull);
      expect(recovered.retryCount, 0);
      expect(recovered.rejectedBangumiSubjectId, isNull);
    },
  );

  test(
    'caps each launch at five serial inspections with 500ms between entries',
    () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      for (var index = 0; index < 6; index++) {
        await history.upsert(
          _entry(
            'Anime ${String.fromCharCode(65 + index)} - 01.mkv',
            order: index,
          ),
        );
      }
      final watch = Stopwatch()..start();
      final startTimes = <Duration>[];
      final endTimes = <Duration>[];
      final home = _home(history, (_) async {
        startTimes.add(watch.elapsed);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        endTimes.add(watch.elapsed);
        return _search([]);
      });

      await home.coordinator.backfillHomeCovers();
      await home.coordinator.backfillHomeCovers();

      expect(startTimes, hasLength(5));
      for (var i = 1; i < startTimes.length; i++) {
        expect(
          startTimes[i] - endTimes[i - 1],
          greaterThanOrEqualTo(const Duration(milliseconds: 500)),
        );
      }
      expect(
        history.entries.where((entry) => entry.failureReason != null),
        hasLength(5),
      );
    },
  );

  test('known downloaded subject retries only its poster during a prior network backoff', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final entry = _entry(_mygoFile);
    await history.upsert(entry);
    const url = 'https://lain.bgm.tv/pic/cover/l/01/23/428735_cover.jpg';
    await history.updateRecentBangumi(
      entry,
      subjectId: 428735,
      chineseTitle: _mygo,
      coverUrl: url,
      failureReason: 'bangumi_cover_download_failed',
      retryCount: 2,
      nextRetryAt: _now.add(const Duration(hours: 6)),
    );
    final calls = <String>[];
    final home = _home(history, (_) async => fail('unnecessary API request'),
        onCover: calls.add, clock: () => _now);
    await home.coordinator.backfillHomeCovers();
    expect(calls, [url]);
    expect(history.findByLocator(entry.locator)!.failureReason, isNull);
    expect(history.findByLocator(entry.locator)!.bangumiSubjectId, 428735);
  });

  test(
    'persists the 1h, 6h and 24h backoff and retries only when due',
    () async {
      final sandbox = await Directory.systemTemp.createTemp(
        'vela_v0101_retry_',
      );
      addTearDown(() => sandbox.delete(recursive: true));
      final path = p.join(sandbox.path, 'vela_state.json');
      final entry = _entry(_mygoFile);
      DateTime now = _now;
      var calls = 0;
      final initial = LocalWatchHistoryStore(stateFilePath: path);
      await initial.upsert(entry);

      for (final (index, hours) in [1, 6, 24, 24].indexed) {
        final launch = LocalWatchHistoryStore(stateFilePath: path);
        await launch.load();
        final home = _home(launch, (_) async {
          calls++;
          return _search([]);
        }, clock: () => now);
        await home.coordinator.backfillHomeCovers();
        final failure = launch.findByLocator(entry.locator)!;
        expect(failure.failureReason, 'no_confident_bangumi_match');
        expect(failure.nextRetryAt, now.add(Duration(hours: hours)));
        expect(failure.retryCount, (index + 1).clamp(1, 3));
        final early = _home(
          launch,
          (_) async {
            fail('a new launch must honor the persisted retry date');
          },
          clock: () =>
              failure.nextRetryAt!.subtract(const Duration(seconds: 1)),
        );
        await early.coordinator.backfillHomeCovers();
        now = failure.nextRetryAt!;
      }
      expect(calls, 4);
    },
  );
}
