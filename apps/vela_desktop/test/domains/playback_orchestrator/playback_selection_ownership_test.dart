import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart'
    show shellEpisodeNavigation, StreamPlayIntent;
import 'package:vela_desktop/src/app/stream_session_binding.dart' show encodeStreamRecentLocator;
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart' show SqliteLibraryRepository, StreamLibraryRepository;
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

  Future<void> initialize(VelaPlayerController controller, {bool borrowedProfile = false}) async {
    player = controller;
    addTearDown(player.dispose);
    // The owning harness cannot drain writes made by a different player.
    if (borrowedProfile) addTearDown(player.closeWindow);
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

  void finishVideo(PlaybackState live) {
    final video = live.copyWith(
      position: const Duration(milliseconds: 40), tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
    );
    backend.emitState(video);
    backend.emitState(video.copyWith(status: PlaybackStatus.completed, position: live.duration));
  }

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
      if (onlineWins) {
        // This player borrows the other harness's directory. Finish its writes
        // before that harness disposes the database and removes the directory.
        final partition = player.multiSourcePlayback.activePartitionIdentity!;
        await player.closeCurrentMedia();
        expect((await h.repo.readStreamProgress(partition))?.positionMs, 1000);
      }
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
      finishVideo(live);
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

  group('handoff and selection ownership', () {
    late _PickerLocal provider;
    late SqliteLibraryRepository borrowedRepo;
    Future<void> Function()? checkShutdown;
    late StreamPlayIntent intent;
    late void Function(Completer<void>?) blockServer;
    late void Function() serveSecond;

    setUp(() async {
      final h = await f.start();
      addTearDown(h.close);
      borrowedRepo = h.repo;
      checkShutdown = null;
      addTearDown(() async { await checkShutdown?.call(); });
      provider = _PickerLocal(history);
      intent = f.intent(rules: [f.rule(name: 'Alpha Rule', host: 'alpha')]);
      blockServer = (gate) => h.server.gate = gate;
      serveSecond = () => h.server.episodeName = '第二季 第2集';
      await initialize(VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider, identityResolver: ControlCenterFakeMediaProvider(), historyStore: history,
        settingsStore: AppSettingsStore(persistToDisk: false),
        catalogRepository: h.repo, dataDir: h.dataDir,
        streamHttpClient: h.server, streamLeaseFactory: h.leases.open,
      ), borrowedProfile: true);
    });

    Future<void> recent(String path) => player.openRecentEntry(RecentWatchEntry(
      locator: path, episodeKey: path, displayTitle: 'Local', lastPosition: Duration.zero,
      duration: backend.defaultDuration, lastOpenedAt: DateTime.utc(2026),
    ));
    Future<void> waitForStream(int count) => f.wait(
      () => getUris().length == count && getUris().last.startsWith('http'),
      reason: 'online backend open #$count',
    );
    void confirm() {
      final request = backend.openRequests.last;
      backend.emitState(f.video(request.uri, request.startPosition + const Duration(seconds: 1)));
    }
    int revision() => player.playbackQueueCoordinator.selectionRevision;
    Future<void> folder(String path) => player.handleDroppedPaths([File(path).parent.path]);

    for (final mode in ['history', 'single video', 'multiple videos', 'picker']) {
      test('unconfirmed stream yields to $mode even after late output', () async {
        final b = await create('B/01'), c = await create('B/02');
        final stream = player.openStreamPlay(intent);
        await waitForStream(1);
        final old = getUris().single;
        expect(player.streamPlaybackSession.streamSessionBinding.hasPendingOpen, isTrue);
        provider.picked.complete(b);
        await switch (mode) {
          'history' => recent(b),
          'picker' => player.pickAndOpenLocalVideo(),
          _ => player.handleDroppedPaths([b, if (mode == 'multiple videos') c]),
        };
        expect((await stream).opened, isFalse);
        expect(getUris(), [old, b]);
        backend.emitState(f.video(old, const Duration(seconds: 2)));
        await pumpEventQueue();
        expect(player.playbackState.currentUri, b);
        expect(player.currentItem?.locator, b);
        expect(player.localQueueSnapshot().current?.item.locator, b);
        expect(player.localQueueSnapshot().next?.item.locator, c);
        expect(errors, isEmpty);
      });
    }

    test('manual next during first frame transfer keeps the online queue', () async {
      final first = player.openStreamPlay(intent);
      await waitForStream(1);
      serveSecond();
      confirm();
      expect(player.streamPlaybackSession.streamSessionBinding.hasPendingOpen, isTrue);
      final next = player.playNextLocalEpisode(silent: true);
      expect((await first).opened, isTrue);
      await waitForStream(2);
      confirm();
      await next;
      expect(player.localQueueSnapshot().current?.logicalEpisodeKey, intent.chapters.last.episode);
      expect(player.playbackState.currentUri, getUris().last);
      expect(errors, isEmpty);

      final partition = player.multiSourcePlayback.activePartitionIdentity!;
      bool? disposedAtFirstDrain;
      player.drainHomeCoverJobsBeforeShutdown = () async {
        disposedAtFirstDrain ??= player.isDisposed;
      };
      checkShutdown = () async {
        expect(disposedAtFirstDrain, isFalse, reason: 'close the borrowing player before disposal');
        expect((await borrowedRepo.readStreamProgress(partition))?.positionMs, 1000);
      };
    });

    for (final subtitle in [false, true]) {
      test('two queued directories keep B and its subtitle=$subtitle', () async {
        final a = await create('A/01'), b = await create('B/01');
        final sub = await File.fromUri(root.uri.resolve('b.ass')).create();
        final owners = <String?>[];
        player.toastListenable.addListener(() {
          final toast = player.activeToast;
          if (toast?.title == '已加载外挂字幕' && toast?.subtitle == 'b.ass') {
            owners.add(player.currentItem?.locator);
          }
        });
        await Future.wait([folder(a), folder(b), if (subtitle) player.handleDroppedPaths([sub.path])]);
        expect(getUris(), [a, b]);
        expect(player.currentItem?.locator, b);
        expect(player.localQueueSnapshot().current?.item.locator, b);
        expect(owners, [if (subtitle) b]);
        expect(errors, isEmpty);
      });
    }

    for (final mode in ['history', 'online', 'video']) {
      test('new $mode supersedes both queued directory scans', () async {
        final a = await create('A/01'), b = await create('B/01'), c = await create('C/01');
        final pending = Future.wait([folder(a), folder(b)]);
        if (mode == 'online') {
          final opening = player.openStreamPlay(intent);
          await pending;
          await waitForStream(1);
          confirm();
          expect((await opening).opened, isTrue);
          expect(getUris(), [startsWith('http')]);
        } else {
          await Future.wait([pending, mode == 'history' ? recent(c) : player.handleDroppedPaths([c])]);
          expect(getUris(), [c]);
        }
      });
    }

    test('empty folder and sidecars do not revoke an unconfirmed stream', () async {
      final empty = await Directory.fromUri(root.uri.resolve('empty')).create();
      final stream = player.openStreamPlay(intent);
      await waitForStream(1);
      final before = revision();
      await player.handleDroppedPaths([empty.path]);
      await player.handleDroppedPaths(['b.ass', 'b.xml', 'b.flac']);
      expect(revision(), before);
      confirm();
      expect((await stream).opened, isTrue);
      expect(getUris(), [startsWith('http')]);
    });

    for (final mode in ['retry', 'source', 'replay', 'chapter']) {
      test('shell $mode invalidates earlier history stat immediately', () async {
        final path = await create('A/01');
        final first = player.openStreamPlay(intent);
        await waitForStream(1);
        confirm();
        expect((await first).opened, isTrue);
        final shell = shellEpisodeNavigation(player);
        final disk = holdStat(path, () => recent(path));
        await entered.future.timeout(const Duration(seconds: 3));
        final before = revision();
        final gate = Completer<void>();
        addTearDown(() { if (!gate.isCompleted) gate.complete(); });
        blockServer(gate);
        if (mode == 'chapter') serveSecond();
        final request = switch (mode) {
          'retry' => shell.navigate(intent).then((result) => result.opened),
          'source' => shell.navigate(f.intent(
            rules: intent.rules, manualRuleId: intent.rules.single.document.id,
            autoSelectSource: false,
          )).then((result) => result.opened),
          _ => shell.openLogicalEpisode(mode == 'chapter' ? intent.chapters.last.episode : intent.selectedEpisode),
        };
        final submitted = revision();
        release.complete();
        await disk;
        gate.complete();
        expect(getUris(), isNot(contains(path)));
        expect(submitted, before + 1);
        await waitForStream(2);
        confirm();
        expect(await request, isTrue);
        expect(player.playbackState.currentUri, getUris().last);
        expect(errors, isEmpty);
      });
    }

    test('shell navigation supersedes an unfinished multi-source lookup', () async {
      final old = player.openLogicalEpisode(LogicalEpisodeKey('missing', 'ep1'));
      final stream = shellEpisodeNavigation(player).navigate(intent);
      final outcome = (await old).outcome;
      await waitForStream(1);
      confirm();
      expect((await stream).opened, isTrue);
      expect(outcome, MultiSourcePlaybackOutcome.cancelled);
      expect(errors, isEmpty);
    });

    test('close after cancelling a handoff still fences slow history', () async {
      final b = await create('B/01');
      final first = player.openStreamPlay(intent);
      await waitForStream(1);
      final disk = holdStat(b, () => recent(b));
      await entered.future.timeout(const Duration(seconds: 3));
      await player.closeCurrentMedia();
      release.complete();
      await disk;
      expect((await first).opened, isFalse);
      expect(getUris(), [startsWith('http')]);
      expect(player.currentItem, isNull);
    });

    for (final mode in ['picker', 'folder', 'subtitle', 'launch', 'retry']) {
      test('late B02 after EOF while preparing $mode', () async {
        final b = await create('B/B01'), b2 = await create('B/B02'), c = await create('C/C01');
        // Finish the OS stat before releasing it so the queue can publish B02
        // in microtasks while the folder worker still owes its first event.
        final caller = Zone.current;
        final pending = IOOverrides.runZoned(
          () => player.openMediaItem(provider.createLocalPlaybackItem(b)),
          stat: (path) async {
            final stat = await caller.run(() => FileStat.stat(path));
            if (path == b2 && !entered.isCompleted) {
              entered.complete();
              await release.future;
            }
            return stat;
          },
        );
        await entered.future.timeout(const Duration(seconds: 3));
        await f.wait(() => player.currentItem?.locator == b && !player.openingMediaNotifier.value.isOpening);
        final live = backend.currentState;
        finishVideo(live);
        expect(player.playbackEndState!.canAutoAdvance, isFalse);
        final gate = Completer<void>();
        addTearDown(() { if (!gate.isCompleted) gate.complete(); });
        blockServer(gate);
        final online = mode == 'launch' || mode == 'retry';
        final previous = mode == 'retry' ? player.openStreamPlay(intent) : null;
        final ready = Completer<void>();
        player.queueListenable.addListener(() {
          if (!ready.isCompleted && player.playbackEndState?.canAutoAdvance == true) ready.complete();
        });
        final before = revision();
        var opened = false;
        final choice = switch (mode) {
          'picker' => player.pickAndOpenLocalVideo(),
          'folder' => folder(c),
          'launch' || 'retry' => (mode == 'retry' ? player.retryStreamPlay() : player.openStreamPlay(intent))
              .then<void>((result) { opened = result.opened; }),
          _ => player.handleDroppedPaths(['b.ass']),
        };
        release.complete();
        await ready.future.timeout(const Duration(seconds: 3));
        expect(player.playbackEndState?.next?.item.locator, b2);
        if (mode == 'folder') expect(revision(), before, reason: 'still scanning');
        await player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
        provider.picked.complete(c);
        gate.complete();
        if (online) {
          expect(getUris(), [b]);
          await waitForStream(2);
          confirm();
        }
        await Future.wait([choice, pending]);
        if (previous != null) expect((await previous).opened, isFalse);
        if (online) expect(opened, isTrue);
        expect(getUris(), [b, mode == 'subtitle' ? b2 : online ? startsWith('http') : c]);
      });
    }

    List<String?> attachmentOwners(String name, String title) {
      final owners = <String?>[];
      player.toastListenable.addListener(() {
        final toast = player.activeToast;
        if (toast?.title == title && toast?.subtitle == name) {
          owners.add(player.currentItem?.locator);
        }
      });
      return owners;
    }

    for (final (id, inputs) in [
      ('01A', ['b.ass']),
      ('01B', ['b.xml', 'b.flac']),
      ('01C', ['empty']),
      ('01D', ['close']),
    ]) {
      test('R3-$id unconfirmed stream to folder during stat: $inputs', () async {
        final expected = <Object>[];
        final current = <String?>[], queued = <String?>[], targets = <String?>[];
        final subtitles = attachmentOwners('b.ass', '已加载外挂字幕');
        final audio = attachmentOwners('b.flac', '已加载外挂音轨');
        for (final input in inputs) {
          entered = Completer<void>();
          release = Completer<void>();
          final b = await create('B-$input/01');
          final uri = root.uri.resolve(input);
          final extra = switch (input) {
            'close' => null,
            'empty' => (await Directory.fromUri(uri).create()).path,
            _ => (await File.fromUri(uri).create()).path,
          };
          final count = backend.openRequests.length;
          final stream = player.openStreamPlay(intent);
          await waitForStream(count + 1);
          expect(player.streamPlaybackSession.streamSessionBinding.hasPendingOpen, isTrue);
          final before = revision();
          final disk = holdStat(b, () => folder(b));
          await entered.future.timeout(const Duration(seconds: 3));
          expect(revision(), before + 1, reason: 'folder claimed selection before stat');
          final follow = extra == null ? player.closeCurrentMedia() : player.handleDroppedPaths([extra]);
          if (extra == null) await follow;
          release.complete();
          await Future.wait([disk, follow]);
          expect((await stream).opened, isFalse);
          expected.addAll([startsWith('http'), if (extra != null) b]);
          targets.add(extra == null ? null : b);
          current.add(player.currentItem?.locator);
          queued.add(player.localQueueSnapshot().current?.item.locator);
        }
        expect(getUris(), expected);
        expect(current, targets);
        expect(queued, targets);
        if (inputs.contains('b.ass')) expect(subtitles, [targets.single]);
        if (inputs.contains('b.flac')) expect(audio, [targets.last]);
        expect(errors, isEmpty);
      });
    }

    for (final (id, mode) in [
      ('02A', 'queued folder'),
      ('02B', 'queued folder and subtitle'),
      ('02C', 'subtitle only'),
      ('02D', 'launch folder scanning'),
    ]) {
      test('R3-$id late sibling after EOF: $mode', () async {
        final b = await create('B/B01'), b2 = await create('B/B02'), c = await create('C/C01');
        final sub = await File.fromUri(root.uri.resolve('c.ass')).create();
        final owners = attachmentOwners('c.ass', '已加载外挂字幕');
        final launch = id == '02D', onlySubtitle = id == '02C';
        // Keep the drop tail busy for A-C. D needs an idle tail so the launch
        // actually enters the scanner before the sibling is published.
        final caller = Zone.current;
        final pending = IOOverrides.runZoned(
          () => launch ? player.openMediaItem(provider.createLocalPlaybackItem(b))
              : player.handleDroppedPaths([b]),
          stat: (path) async {
            final stat = await caller.run(() => FileStat.stat(path));
            if (path == b2 && !entered.isCompleted) {
              entered.complete();
              await release.future;
            }
            return stat;
          },
        );
        await entered.future.timeout(const Duration(seconds: 3));
        await f.wait(() => player.currentItem?.locator == b && !player.openingMediaNotifier.value.isOpening);
        expect(player.localQueueSnapshot().entries.single.item.locator, b);
        final live = backend.currentState;
        finishVideo(live);
        expect(player.playbackEndState!.canAutoAdvance, isFalse);
        final ready = Completer<void>();
        player.queueListenable.addListener(() {
          if (!ready.isCompleted && player.playbackEndState?.canAutoAdvance == true) ready.complete();
        });
        final before = revision();
        final choices = [
          if (launch)
            player.playbackQueueCoordinator.enqueueLocalPaths([File(c).parent.path], expandFolders: true)
          else if (!onlySubtitle) folder(c),
          if (id == '02B' || onlySubtitle) player.handleDroppedPaths([sub.path]),
        ];
        release.complete();
        await ready.future.timeout(const Duration(seconds: 3));
        expect(player.playbackEndState?.next?.item.locator, b2);
        expect(revision(), before, reason: 'no folder selection yet');
        await player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
        await Future.wait([pending, ...choices]);
        final target = onlySubtitle ? b2 : c;
        expect(getUris(), [b, target]);
        expect(player.currentItem?.locator, target);
        expect(player.localQueueSnapshot().current?.item.locator, target);
        if (id == '02B') expect(owners, [c]);
        expect(errors, isEmpty);
      });
    }
  });

  group('R4 deferred EOF', () {
    late String b, b2, c, dirC;
    late Completer<void> quality;

    setUp(() async {
      await initialize(VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local, identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: history, settingsStore: AppSettingsStore(persistToDisk: false),
      ));
      b = await create('B/B01');
      b2 = await create('B/B02');
      c = await create('C/C01');
      dirC = File(c).parent.path;
      await player.handleDroppedPaths([b, b2]);
      expect(player.localQueueSnapshot().next?.item.locator, b2);
      quality = Completer<void>();
      addTearDown(() { if (!quality.isCompleted) quality.complete(); });
    });

    // Isolate.run does not inherit IOOverrides. Hold the caller's microtasks
    // (including delivery of the scan result), leaving other zones free to run.
    Future<void> hold(Completer<void> gate, Future<void> Function() start) {
      final caller = Zone.current;
      return runZoned(start, zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (_, parent, zone, task) {
          void submit() => parent.scheduleMicrotask(zone, task);
          if (gate.isCompleted) {
            submit();
          } else {
            if (gate == release && !entered.isCompleted) entered.complete();
            caller.run(() => gate.future.then((_) => submit()));
          }
        },
      ));
    }

    Future<void> eof() {
      final live = backend.currentState;
      finishVideo(live);
      expect(player.playbackEndState?.canAutoAdvance, isTrue);
      return player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    }

    Future<void> switchAndAdvance() {
      final switching = hold(quality, () => player.switchQualitySlot(1));
      expect(player.busy, isTrue);
      final revision = player.playbackQueueCoordinator.selectionRevision;
      final next = eof();
      expect(player.playbackQueueCoordinator.selectionRevision, revision + 1);
      expect(getUris(), [b]);
      return Future.wait([switching, next]).then<void>((_) {});
    }

    void check(String? target) {
      expect(getUris(), [b, if (target != null && target != b) target]);
      expect(player.currentItem?.locator, target);
      expect(player.localQueueSnapshot().current?.item.locator, target);
      expect(errors, isEmpty);
    }

    Future<String> empty(String name) async =>
        (await Directory.fromUri(root.uri.resolve(name)).create()).path;

    for (final (id, mode) in [
      ('01A', 'folder'),
      ('01B', 'folder then subtitle'),
      ('01C', 'subtitle then queued folder'),
      ('01D', 'launch folder'),
      ('01E', 'subtitle only'),
      ('02A', 'two empty folders during switch'),
      ('02A', 'invalid launch during switch'),
    ]) {
      test('R4-$id quality first: $mode', () async {
        final sub = await File.fromUri(root.uri.resolve(id == '01B' ? 'c.ass' : 'b.ass')).create();
        final owners = <String?>[];
        player.toastListenable.addListener(() {
          final toast = player.activeToast;
          if (toast?.title == '已加载外挂字幕' && toast?.subtitle == 'c.ass') {
            owners.add(player.currentItem?.locator);
          }
        });
        final invalid = mode.startsWith('invalid');
        final first = invalid ? File.fromUri(root.uri.resolve('missing')).path
            : id == '02A' ? await empty('E1')
            : id == '01C' || id == '01E' ? sub.path : dirC;
        final second = id == '01C' ? dirC : id == '01B' ? sub.path
            : id == '02A' && !invalid ? await empty('E2') : null;
        final advance = switchAndAdvance();
        final revision = player.playbackQueueCoordinator.selectionRevision;
        final pending = hold(release, () => id == '01D' || invalid
            ? player.playbackQueueCoordinator.enqueueLocalPaths([first], expandFolders: true)
            : player.handleDroppedPaths([first]));
        await entered.future.timeout(const Duration(seconds: 3));
        final queued = second == null ? null : player.handleDroppedPaths([second]);
        expect(player.playbackQueueCoordinator.selectionRevision, revision);
        quality.complete();
        if (id == '01E') {
          await advance.timeout(const Duration(seconds: 3));
          check(b2);
        } else {
          await f.wait(() => !player.busy);
          await pumpEventQueue();
        }
        final beforeRelease = getUris().toList();
        release.complete();
        await Future.wait([advance, pending, ?queued]);
        check(id == '01E' || id == '02A' ? b2 : c);
        expect(beforeRelease, [b, if (id == '01E') b2]);
        if (id == '01B') expect(owners, [c]);
      });
    }

    for (final action in ['close', 'resume', 'disable', 'select']) {
      test('R4-01F quality wait cancelled by $action', () async {
        final advance = switchAndAdvance();
        Future<void>? selection;
        switch (action) {
          case 'close':
            await player.closeCurrentMedia();
          case 'resume':
            backend.emitState(backend.currentState.copyWith(status: PlaybackStatus.playing));
          case 'disable':
            await player.setAutoNextEnabled(false);
          case 'select':
            selection = player.handleDroppedPaths([c]);
        }
        quality.complete();
        await advance;
        await selection;
        check(action == 'close' ? null : action == 'select' ? c : b);
      });
    }

    for (final valid in [false, true]) {
      test('R4-02A empty folder then EOF then valid folder=$valid', () async {
        final e1 = await empty('E1'), second = valid ? dirC : await empty('E2');
        final pending = hold(release, () => player.handleDroppedPaths([e1]));
        await entered.future.timeout(const Duration(seconds: 3));
        final revision = player.playbackQueueCoordinator.selectionRevision;
        final next = eof();
        expect(player.playbackQueueCoordinator.selectionRevision, revision);
        final queued = player.handleDroppedPaths([second]);
        release.complete();
        await Future.wait([pending, next, queued]);
        check(valid ? c : b2);
      });
    }

    test('R4-02B scanner error reaches caller and preserves this EOF', () async {
      final dir = await empty('fault');
      final failed = runZoned(
        () => player.handleDroppedPaths(_ScanFault([dir])),
        zoneValues: {#scanCaller: true},
      );
      final caught = expectLater(failed, throwsA(isA<StateError>().having(
        (e) => e.message, 'message', 'scan worker fault',
      )));
      await Future.wait([eof(), caught]);
      check(b2);
      await player.handleDroppedPaths([dirC]);
      expect(getUris(), [b, b2, c]);
    });
  });
}

class _PickerLocal extends _Local {
  _PickerLocal(super.history);
  final picked = Completer<String?>();

  @override
  Future<String?> pickLocalVideoPath({String? initialDirectory}) => picked.future;
}

// Preserve the input across trim/map/toList, then fail only when the worker
// isolate iterates it. Unlike FileSystemException, this escapes the scanner.
class _ScanFault<T> extends Iterable<T> implements List<T> {
  _ScanFault(this.values);
  final List<T> values;

  @override
  int get length => values.length;

  @override
  List<R> cast<R>() => values.cast<R>();

  @override
  Iterator<T> get iterator {
    if (Zone.current[#scanCaller] != true) throw StateError('scan worker fault');
    return values.iterator;
  }

  @override
  Iterable<R> map<R>(R Function(T) convert) => _ScanFault(values.map(convert).toList());

  @override
  List<T> toList({bool growable = true}) => this;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
