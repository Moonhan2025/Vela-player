import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart' show encodeStreamRecentLocator;
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import '../../stream_session_binding_test.dart' show streamFixtures;

class _Local extends LocalFileMediaSourceProvider {
  _Local(LocalWatchHistoryStore history) : super(historyStore: history);
  String? denied;

  @override
  Future<List<String>> listSiblingVideoPaths(String filePath) {
    if (filePath == denied) throw FileSystemException('access denied', filePath);
    return super.listSiblingVideoPaths(filePath);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late MultiSourceTestBackend backend;
  late LocalWatchHistoryStore history;
  late _Local local;
  late VelaPlayerController player;
  late Completer<void> entered, release;
  final errors = <String>[];
  final f = streamFixtures;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('playback-selection-');
    addTearDown(() => root.delete(recursive: true));
    history = LocalWatchHistoryStore(persistToDisk: false);
    local = _Local(history);
    backend = MultiSourceTestBackend()..defaultDuration = const Duration(seconds: 12);
    addTearDown(backend.dispose);
    entered = Completer<void>();
    release = Completer<void>();
    errors.clear();
  });

  Future<String> create(String name) async {
    final file = File.fromUri(root.uri.resolve('$name.mkv'));
    await file.create(recursive: true);
    await file.writeAsString(name);
    return file.path.replaceAll('\\', '/');
  }

  Future<void> initialize(VelaPlayerController controller) async {
    player = controller;
    addTearDown(player.dispose);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    player.toastListenable.addListener(() {
      final toast = player.activeToast;
      if (toast?.kind.name == 'error') errors.add(toast!.title);
    });
    await player.initialize();
  }

  Future<void> holdStat(String path, Future<void> Function() start) {
    final caller = Zone.current;
    return IOOverrides.runZoned(start, stat: (file) async {
      if (file == path && !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
      return caller.run(() => FileStat.stat(file));
    });
  }

  Iterable<String> getUris() => backend.openRequests.map((request) => request.uri);

  for (final scenario in [
    'local then online, local returns first',
    'local then online, online returns first',
    'online then local, online returns first',
    'online then local, local returns first',
    'close', 'dispose', 'online rules disabled', 'single drop', 'multiple drop',
  ]) {
    test('selection before first await: $scenario', () async {
      final h = await f.start();
      addTearDown(h.close);
      final catalog = Completer<void>(), resume = Completer<void>();
      final rule = f.rule(name: 'Alpha Rule', host: 'alpha');
      final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => h.repo);
      final disabled = scenario == 'online rules disabled';
      expect(await binding.writeRuleSnapshot(StreamRuleBindingSnapshot(rules: [
        StreamRuleStoredRule(document: rule.document, enabled: !disabled, compiled: rule),
      ]).toJsonString()), isTrue);
      await initialize(VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local, identityResolver: local, historyStore: history,
        settingsStore: AppSettingsStore(persistToDisk: false),
        catalogRepository: h.repo, dataDir: h.dataDir,
        streamHttpClient: h.server, streamLeaseFactory: h.leases.open,
        bangumiSearchClient: HttpBangumiSearchClient(client: MockClient((request) async {
          if (request.url.path == '/v0/episodes') {
            if (!catalog.isCompleted) catalog.complete();
            await resume.future;
          }
          return http.Response('offline', 404);
        })),
      ));
      addTearDown(() {
        if (!resume.isCompleted) resume.complete();
      });
      final path = await create('Local01');
      final paths = [path, if (scenario == 'multiple drop') await create('Local02')];
      final key = LogicalEpisodeKey('bangumi:88001', 'bangumi:88001:ep:801');
      final online = RecentWatchEntry(
        locator: encodeStreamRecentLocator(key), episodeKey: key.episodeKey,
        episodeNumber: 1, displayTitle: '第1集', bangumiSubjectId: 88001,
        bangumiChineseTitle: 'Target Work 第二季', lastPosition: Duration.zero,
        duration: const Duration(minutes: 24), lastOpenedAt: DateTime.utc(2026),
      );
      final file = RecentWatchEntry(
        locator: path, episodeKey: path, displayTitle: 'Local01', lastPosition: Duration.zero,
        duration: backend.defaultDuration, lastOpenedAt: DateTime.utc(2026),
      );
      final onlineWins = scenario.startsWith('local then online');
      final localFirst = onlineWins || disabled;
      late Future<void> disk, stream;
      Future<void> startLocal() async {
        disk = holdStat(path, () => scenario.endsWith('drop')
            ? player.handleDroppedPaths(paths) : player.openRecentEntry(file));
        await entered.future.timeout(const Duration(seconds: 3));
      }
      Future<void> startStream() async {
        stream = player.openRecentEntry(online);
        if (!disabled) await catalog.future.timeout(const Duration(seconds: 3));
      }
      await (localFirst ? startLocal() : startStream());
      await (localFirst ? startStream() : startLocal());
      final closing = scenario == 'close' || scenario == 'dispose';
      if (scenario == 'close') await player.closeCurrentMedia();
      if (scenario == 'dispose') player.dispose();
      Future<void> finishLocal() {
        release.complete();
        return disk;
      }
      Future<void> finishStream() async {
        resume.complete();
        var done = false;
        final settled = stream.whenComplete(() => done = true);
        await f.wait(() => done || getUris().any((uri) => uri.startsWith('http')));
        if (!done) backend.emitState(f.video(getUris().last, const Duration(seconds: 1)));
        await settled;
      }
      if (scenario.endsWith('local returns first')) {
        await finishLocal();
        await finishStream();
      } else {
        await finishStream();
        await finishLocal();
      }
      if (disabled || closing) {
        expect(getUris(), isEmpty);
        expect(player.currentItem, isNull);
        expect(errors, disabled ? ['在线播放失败'] : isEmpty);
        expect(h.leases.issued, 0);
        return;
      }
      expect(getUris(), onlineWins ? [startsWith('http')] : [path]);
      expect(player.playbackState.currentUri, getUris().single);
      expect(player.currentItem?.locator, onlineWins ? online.locator : path);
      expect(player.localQueueSnapshot().current?.item.locator, player.currentItem?.locator);
      expect(h.leases.issued, onlineWins ? 1 : 0);
      expect(history.findByLocator(onlineWins ? path : online.locator), isNull);
      expect(errors, isEmpty);
    });
  }

  test('direct stream supersedes a pending logical episode lookup without a stale toast', () async {
    final h = await f.start();
    addTearDown(h.close);
    h.server.gate = release;
    final rule = f.rule(name: 'Alpha Rule', host: 'alpha');
    final before = h.controller.activeToast;
    final previous = h.controller.openLogicalEpisode(LogicalEpisodeKey('missing', 'ep1'));
    final selected = f.open(h, f.intent(rules: [rule]));
    final old = await previous;
    final toast = h.controller.activeToast;
    release.complete();
    expect((await selected).opened, isTrue);
    expect(h.backend.openRequests, hasLength(1));
    expect(old.outcome, MultiSourcePlaybackOutcome.cancelled);
    expect(toast, same(before));
  });

  for (final scenario in ['EOF', 'siblings ready', 'denied', 'replace', 'close', 'dispose']) {
    test('local queue ownership: $scenario', () async {
      await initialize(VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local, identityResolver: local, historyStore: history,
      ));
      final a = await create('A/A01'), a2 = await create('A/A02');
      final b = await create('B/B01'), b2 = await create('B/B02');
      final c = await create('C/C01');
      Future<void> open(String path) => player.openMediaItem(local.createLocalPlaybackItem(path));
      List<String> queue() => player.localQueueSnapshot().entries.map((e) => e.item.locator).toList();
      await open(a);
      expect(queue(), [a, a2]);
      if (scenario == 'denied') local.denied = b;
      final pending = holdStat(b2, () => open(b));
      if (scenario == 'denied') {
        await pending;
      } else {
        await entered.future.timeout(const Duration(seconds: 3));
      }
      await f.wait(() => player.currentItem?.locator == b && !player.openingMediaNotifier.value.isOpening);
      final during = queue();
      if (scenario == 'siblings ready') {
        release.complete();
        await pending;
        expect(queue(), [b, b2]);
      }
      final live = backend.currentState;
      expect(live.currentUri, b);
      backend.emitState(live.copyWith(status: PlaybackStatus.completed, position: live.duration));
      final end = player.playbackEndState!;
      if (scenario == 'EOF' || scenario == 'siblings ready' || scenario == 'denied') {
        if (end.canAutoAdvance) await player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
      }
      if (scenario == 'replace') await open(c);
      if (scenario == 'close') await player.closeCurrentMedia();
      if (scenario == 'dispose') player.dispose();
      final beforeRelease = queue();
      if (!release.isCompleted) release.complete();
      await pending;
      await pumpEventQueue();
      expect(getUris(), [a, b, if (scenario == 'siblings ready') b2, if (scenario == 'replace') c]);
      expect(during, [b]);
      expect(end.next?.item.locator, scenario == 'siblings ready' ? b2 : null);
      if (scenario == 'EOF') {
        expect(queue(), [b, b2]);
      } else {
        expect(queue(), beforeRelease);
      }
      if (scenario == 'close') expect(queue(), isEmpty);
      if (scenario == 'replace') expect(queue(), [c]);
      expect(errors, isEmpty);
    });
  }
}
