import 'dart:async';
import 'dart:io';

import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart' show SqliteLibraryRepository;
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/multi_source_playback_coordinator.dart';
import 'package:vela_desktop/src/app/playback_session.dart';
import 'package:vela_desktop/src/storage/stream_repository/models.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';

import 'stream_startup_speedup_s1_test.dart' hide main;
import 'stream_play_request_test.dart' hide main;

class _Directory implements StreamRuleHttpClient {
  _Directory(this.body);
  final String Function(Uri) body;
  final seen = <Uri>[];
  @override
  Future<StreamRuleHttpResult> send(StreamRuleTransportRequest request, {required StreamRequestCancellation cancellation}) async {
    seen.add(request.uri);
    return fixtureOk(body(request.uri), finalUri: request.uri.toString());
  }
}

const _video = '<video src="/video.mp4"></video>';
const _work = StreamEpisodeQuery(aliases: ['Example'], seasonNumber: 1, episodeNumber: 1);
const _second = StreamEpisodeQuery(aliases: ['Example'], seasonNumber: 2, episodeNumber: 1);

StreamPlayRequest _request(
  Scenario s,
  List<CompiledStreamRule> rules, {
  StreamRuleHttpClient? client,
  StreamEpisodeQuery work = _work,
  int? road,
  StreamPlayOpenCallback? open,
  StreamOpenBudgetConfig budget = const StreamOpenBudgetConfig(),
}) {
  final base = s.request(rules);
  return StreamPlayRequest(
    lifecycle: s.lifecycle,
    rules: rules,
    work: work,
    episode: base.episode,
    manualRoadIndex: road,
    budgetConfig: budget,
    httpClient: client ?? s.client,
    healthStore: s.health,
    leaseFactory: base.leaseFactory,
    open: open ?? base.open,
  );
}

class _Player extends Fake implements MultiSourcePlaybackCoordinator {
  late StreamSessionBinding binding;
  final opened = <SourceItemRef>[];
  final stopped = <int>[];
  final first = Completer<void>();
  bool verify = true;

  @override
  void onVerifiedOutput(int generation, {int? samplePositionMs}) => expect(generation, opened.length);
  @override
  bool Function() cancelPendingOpen() =>
      () => true;

  @override
  Future<MultiSourcePlaybackResult> openStreamCandidate({
    required LogicalEpisodeKey episode,
    required SourceItemRef source,
    required StreamIdentity identity,
    required MediaOpenRequest request,
    required List<PlaybackQueueEntry> queue,
    required String title,
    bool automatic = false,
    bool explicitNearbyAttempt = false,
    int? startPositionMs,
  }) async {
    opened.add(source);
    final generation = opened.length;
    await binding.onStreamGenerationAssigned(generation);
    if (!first.isCompleted) first.complete();
    if (verify) await binding.onVerifiedOutput(generation);
    return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.playing);
  }
}

StreamPlayChapter _chapter(StreamPlayRequest r) =>
    StreamPlayChapter(episode: r.episode, query: r.work, displayTitle: 'Example', seriesTitle: 'Example');

class _Mixed extends Client {
  @override
  Future<StreamRuleHttpResult> send(StreamRuleTransportRequest request, {required StreamRequestCancellation cancellation}) async {
    if (request.uri.host.startsWith('missing.')) return fixtureOk('<root/>');
    if (request.uri.host.startsWith('timeout.')) return const StreamRuleHttpResult.failure(StreamFetchStatus.timeout);
    return super.send(request, cancellation: cancellation);
  }
}

void main() {
  test('P0 sparse recent episode 30 cannot become S2E1', () {
    final key = LogicalEpisodeKey('series-target', 's02e30');
    final entry = RecentWatchEntry(
      locator: encodeStreamRecentLocator(key),
      displayTitle: 'Example 第二季 第30集',
      episodeKey: key.episodeKey,
      episodeNumber: 30,
      lastPosition: Duration.zero,
      duration: Duration.zero,
      lastOpenedAt: DateTime.utc(2026),
    );
    final query = buildStreamRecentChapters(
      [entry],
      entry,
      key,
      metadata: (aliases: ['Example'], title: 'Example', season: 2),
    ).single.query;
    expect(query.episodeNumber, 30);
    expect(query.seasonEpisodeNumber, isNull);
  });

  test('P0 mixed absolute and relative road needs confirmation', () {
    final result = matchStreamChapterRoads(
      work: const StreamEpisodeQuery(aliases: ['Example'], seasonNumber: 2, episodeNumber: 26, seasonEpisodeNumber: 1),
      confirmedSeasonNumber: 2,
      roads: [
        const StreamChapterRoad(roadIndex: 0, roadNumber: 1, roadName: 'main', chapterNames: ['第1集', '第26集']),
      ],
    ).single;
    expect(result.tier, StreamMatchTier.ambiguousConfirm);
    expect(result.uniqueAllowedChapterIndex, isNull);
  });

  test('P0 exact title outranks containment across all works', () {
    final result = matchStreamSearchResults(
      work: _work,
      candidates: const [
        StreamSearchCandidate(title: 'Example 外传'),
        StreamSearchCandidate(title: 'Example'),
      ],
    );
    expect(result.uniqueAllowedIndex, 1);
  });

  test('A07 fallback road has the same identity as explicit road two', () async {
    final s = Scenario();
    final client = _Directory(
      (u) => switch (u.path) {
        '/search' => fixtureSearchBody('Example', '/work'),
        '/work' => fixtureChapterBody(episodeName: '第1集', firstHref: '/bad', secondHref: '/good'),
        '/good' => _video,
        _ => '<html></html>',
      },
    );
    final rules = [rule('backup')];
    for (final road in [null, 1]) {
      final result = await openStreamPlayRequest(_request(s, rules, client: client, road: road));
      expect(result.opened, isTrue);
      expect(result.openedSource!.key, s.handoffs.last.identity.sourceKey);
      await s.handoffs.last.release();
    }
    expect(s.grants.map((u) => u.path), ['/video.mp4', '/video.mp4']);
    expect(s.handoffs.first.source.key, s.handoffs.last.source.key);
    expect(s.handoffs.first.identity, s.handoffs.last.identity);
    final partitions = s.handoffs.map((h) => StreamProgressPartition.fromIdentity(h.identity));
    expect(partitions.first.timelineRef, partitions.last.timelineRef);
    expect(partitions.first.sourceProviderItemId, s.handoffs.last.source.providerItemId);
  });
  test('A01 all fourteen directories get actual HTTP, only last matches', () async {
    final s = Scenario();
    final client = _Directory(
      (u) => switch (u.path) {
        '/search' => u.host.startsWith('r13.') ? fixtureSearchBody('Example', '/work') : '<root/>',
        '/work' => '<div><a href="/play/1">第1集</a></div>',
        _ => _video,
      },
    );
    final result = await openStreamPlayRequest(_request(s, List.generate(14, (i) => rule('r$i')), client: client));
    expect(result.opened, isTrue);
    expect(client.seen.where((u) => u.path == '/search').map((u) => u.host).toSet(), hasLength(14));
    expect(result.stats.queriedCandidates, 14);
    expect(result.stats.openAttempts, 1);
    expect(s.grants.single.host, 'r13.example.test');
    await s.handoffs.single.release();
  });

  test('A02 sixth search bypasses two hung predecessors', () async {
    final s = Scenario();
    final gate = Completer<void>();
    s.client.wait = (u) async {
      if (['r0', 'r1'].contains(u.host.split('.').first)) await gate.future;
    };
    s.client.page = (u) => u.host.startsWith('r5.') ? _video : '<html/>';
    final result = await openStreamPlayRequest(s.request(List.generate(6, (i) => rule('r$i')))).timeout(const Duration(seconds: 2));
    expect(result.opened, isTrue);
    expect(s.grants.single.host, 'r5.example.test');
    expect(result.stats.unfinishedCandidates, 2);
    gate.complete();
    await s.handoffs.single.release();
  });

  testWidgets('A02 four hung probes leave time for the next batch', (tester) async {
    final s = Scenario();
    final gate = Completer<void>();
    s.client.wait = (u) async {
      if (!u.host.startsWith('r4.')) await gate.future;
    };
    final pending = openStreamPlayRequest(_request(
      s,
      List.generate(5, (i) => rule('r$i')),
      budget: const StreamOpenBudgetConfig(maxConcurrentProbes: 4),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    expect(s.client.requests, hasLength(4));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
    expect(s.grants.single.host, 'r4.example.test');
    final result = await pending;
    expect(result.opened, isTrue);
    expect(result.stats.queriedCandidates, 5);
    expect(result.stats.unfinishedCandidates, 4);
    gate.complete();
    await s.handoffs.single.release();
  });

  test('A01 directory cap counts actual sends across aliases and chapters', () async {
    final s = Scenario();
    final client = _Directory((u) => fixtureSearchBody('Example', '/work'));
    final result = await openStreamPlayRequest(
      _request(s, [rule('one'), rule('two')], client: client, budget: const StreamOpenBudgetConfig(maxDirectoryRequests: 1)),
    );
    expect(client.seen.single.path, '/search');
    expect(result.stats.queriedCandidates, 1);
    expect(result.stats.directoryRequests, 1);
    expect(result.stats.openAttempts, 0);
  });

  test('A03 fourth static resolver passes an active native sniff', () async {
    final s = Scenario()..sniffer = Sniffer();
    s.client.page = (u) => u.host.startsWith('r3.') ? _video : '<html/>';
    final result = await openStreamPlayRequest(s.request(List.generate(4, (i) => rule('r$i', web: i == 0))))
        .timeout(const Duration(seconds: 2));
    expect(s.sniffer!.started, hasLength(1));
    expect(s.sniffer!.cancelled, s.sniffer!.started);
    expect(result.opened, isTrue);
    expect(s.grants.single.host, 'r3.example.test');
    await s.handoffs.single.release();
  });

  test('A04 three empty play pages do not spend player attempts', () async {
    final s = Scenario();
    s.client.page = (u) => u.host.startsWith('r3.') ? _video : '<html/>';
    final result = await openStreamPlayRequest(s.request(List.generate(4, (i) => rule('r$i'))));
    expect(result.opened, isTrue);
    expect(result.stats.qualifiedAttempts, 4);
    expect(result.stats.openAttempts, 1);
    expect(result.stats.shardFailures, 3);
    await s.handoffs.single.release();
  });

  test('A05 unseasoned work requires independent season evidence', () async {
    for (final explicit in [true, false]) {
      final s = Scenario();
      final client = _Directory(
        (u) => switch (u.path) {
          '/search' => fixtureSearchBody('Example', '/work'),
          '/work' => fixtureChapterBody(episodeName: explicit ? '第二季 第1集' : '第1集'),
          _ => _video,
        },
      );
      final result = await openStreamPlayRequest(_request(s, [rule('sequel')], client: client, work: _second));
      expect(result.opened, explicit);
      if (explicit) {
        await s.handoffs.single.release();
      } else {
        expect(result.businessFailures, contains(StreamOpenBusinessFailure.selectionRequired));
        expect(s.grants, isEmpty);
      }
    }
  });

  test('A06 two homonymous titles, only second contains episode', () async {
    final s = Scenario();
    final client = _Directory(
      (u) => switch (u.path) {
        '/search' => '<root><li><span>Example</span><a href="/a">a</a></li><li><span>Example</span><a href="/b">b</a></li></root>',
        '/a' => fixtureChapterBody(episodeName: '第3集'),
        '/b' => fixtureChapterBody(episodeName: '第1集'),
        _ => _video,
      },
    );
    final result = await openStreamPlayRequest(_request(s, [rule('same')], client: client));
    expect(result.opened, isTrue);
    expect(client.seen.map((e) => e.path).take(3), ['/search', '/a', '/b']);
    await s.handoffs.single.release();
  });

  test('A09 three absent works never cool down a source', () async {
    final s = Scenario();
    final r = rule('rare');
    for (var i = 0; i < 3; i++) {
      final result = await openStreamPlayRequest(_request(s, [r], work: StreamEpisodeQuery(aliases: ['Rare$i'], episodeNumber: 1)));
      expect(result.businessFailures, contains(StreamOpenBusinessFailure.wrongWork));
    }
    final health = s.health.read(r.document.id);
    expect(health.cooldownUntil, isNull);
    expect(health.attempts, 0);
  });

  test('A11 superseding a search drops late results and cancels HTTP', () async {
    final s = Scenario();
    final started = Completer<void>(), gate = Completer<void>();
    s.client.wait = (u) async {
      if (u.host.startsWith('old.')) {
        started.complete();
        await gate.future;
      }
    };
    final old = openStreamPlayRequest(s.request([rule('old')]));
    await started.future;
    final current = await openStreamPlayRequest(s.request([rule('new')], episode: 2));
    gate.complete();
    expect((await old).outcome, StreamOpenOutcome.superseded);
    expect(s.client.tokens.first.isCancelled, isTrue);
    expect(current.openedSource!.key, s.handoffs.single.source.key);
    expect(s.grants.single.host, 'new.example.test');
    await s.handoffs.single.release();
  });
  test('A08 confirmed work survives prefetch and automatic next', () async {
    final s = Scenario(), player = _Player(), pre = StreamNextEpisodePrefetcher();
    final rules = [rule('chosen')];
    final r = s.request(rules), next = s.request(rules, episode: 2);
    final binding = player.binding = StreamSessionBinding(
      coordinator: player,
      onFeedback: (_) {},
      prefetcher: pre,
      httpClient: s.client,
      leaseFactory: r.leaseFactory,
    );
    addTearDown(binding.dispose);
    final result = await binding.play(
      StreamPlayIntent(
        workId: 'example',
        chapters: [_chapter(r), _chapter(next)],
        selectedEpisode: r.episode,
        rules: rules,
        manualRuleId: rules.single.document.id,
        manualWorkKeyword: 'manual',
        manualWorkIndex: 7,
        manualWorkItem: StreamRuleSearchItem(name: 'Chosen', url: Uri.parse('https://chosen.example.test/work')),
      ),
    );
    expect(result.opened, isTrue);
    expect(result.stats!.queriedCandidates, 0);
    expect(binding.roads.values.single.single.episodes, hasLength(2));
    await pre.prefetch();
    expect(s.client.requests.where((e) => e.path == '/play/2'), hasLength(1));
    expect(await binding.openLogicalEpisode(next.episode, automatic: true), isTrue);
    expect(player.opened.last.episodeKey, next.episode.episodeKey);
    expect(s.client.requests.where((u) => u.path == '/search'), isEmpty);
    expect(s.client.requests.where((e) => e.path == '/play/2'), hasLength(1));
  });

  test('A10 cancel standby, unload before retrying in the next race', () async {
    final s = Scenario(), player = _Player()..verify = false;
    final rules = [rule('primary'), rule('secondary')];
    final r = s.request(rules);
    final standby = Completer<void>();
    s.client.page = (u) {
      if (u.host.startsWith('secondary.')) standby.complete();
      return _video;
    };
    final binding = player.binding = StreamSessionBinding(
      coordinator: player,
      onFeedback: (_) {},
      httpClient: s.client,
      leaseFactory: r.leaseFactory,
      abortUnconfirmedPlayback: (g, _) async {
        player.stopped.add(g);
      },
    );
    addTearDown(binding.dispose);
    final opening = binding.play(
      StreamPlayIntent(workId: 'example', chapters: [_chapter(r)], selectedEpisode: r.episode, rules: rules),
    );
    await player.first.future.timeout(const Duration(seconds: 2));
    expect(standby.isCompleted, isFalse);
    expect(player.opened, hasLength(1));
    expect(s.released, isEmpty);
    expect(s.grants, hasLength(1));
    await binding.onVerifiedOutput(99);
    expect(s.released, isEmpty);
    player.verify = true;
    await binding.onPlaybackFailure(1);
    final result = await opening;
    expect(result.opened, isTrue);
    expect(standby.isCompleted, isTrue);
    expect(player.stopped, [1]);
    expect(s.released, ['primary.example.test']);
    expect(result.stats!.openAttempts, 2);
    expect(player.opened.last.endpointId, 'stream-rule:${rules.last.document.id}');
    expect(s.grants, hasLength(2));
    expect(s.client.requests.where((u) => u.path == '/play/1'), hasLength(2));
  });

  test('A12 missing, timeout and output error preserve separate counts', () async {
    final s = Scenario(), player = _Player()..verify = false;
    final r = s.request([rule('missing'), rule('timeout'), rule('output')]);
    final binding = player.binding = StreamSessionBinding(
      coordinator: player,
      onFeedback: (_) {},
      httpClient: _Mixed(),
      leaseFactory: r.leaseFactory,
    );
    addTearDown(binding.dispose);
    final future = binding.play(
      StreamPlayIntent(workId: 'example', chapters: [_chapter(r)], selectedEpisode: r.episode, rules: r.rules),
    );
    await player.first.future.timeout(const Duration(seconds: 2));
    await binding.onPlaybackFailure(1);
    final result = await future;
    expect(result.message, isNot(contains('未收录')));
    final stats = result.stats!;
    expect(stats.queriedCandidates, 3);
    expect(stats.unattemptedCandidates, 0);
    expect(stats.unfinishedCandidates, 0);
    expect(stats.failedProbes, 2);
    expect(stats.businessFailures, 1);
    expect(stats.shardFailures, 2);
    expect(stats.openAttempts, 1);
  });

  test('original then page two only for declared paging', () async {
    final s = Scenario();
    final payload = fixtureRulePayload(name: 'Pages')..['searchURL'] = '/search?q=@keyword&p=@page';
    final client = _Directory(
      (u) => switch (u.path) {
        '/search' => u.queryParameters['p'] == '2' ? fixtureSearchBody('Example 第二季', '/work') : '<root/>',
        '/work' => fixtureChapterBody(),
        _ => _video,
      },
    );
    final result = await openStreamPlayRequest(_request(s, [fixtureCompile(payload)], client: client, work: _second));
    expect(result.opened, isTrue);
    expect(client.seen.where((e) => e.path == '/search').map((u) => u.queryParameters['p']), ['1', '2']);
    expect(result.stats.queriedCandidates, 1);
    expect(result.stats.directoryRequests, 3);
    await s.handoffs.single.release();
  });

  test('bounded keyword variants retain original and strip sequel subtitles', () async {
    expect(stripStreamSeasonBaseAlias('Example Ⅱ：星海'), 'Example');
    expect(stripStreamSeasonBaseAlias('Example Part 2'), 'Example');
    final client = _Directory((u) => '<root/>');
    const original = '星！海 Ⅱ';
    await openStreamPlayRequest(
      _request(
        Scenario(),
        [rule('aliases')],
        client: client,
        work: const StreamEpisodeQuery(aliases: [original], episodeNumber: 1),
      ),
    );
    expect(client.seen.map((u) => u.queryParameters['q']), [original, '星！海', '星海']);
  });
  test('A10 output timeout uses remaining road even if first callback never returns', () async {
    final s = Scenario();
    final client = _Directory(
      (u) => switch (u.path) {
        '/search' => fixtureSearchBody('Example', '/work'),
        '/work' => fixtureChapterBody(episodeName: '第1集', firstHref: '/one', secondHref: '/two'),
        '/one' => '<video src="/one.mp4"></video>',
        _ => '<video src="/two.mp4"></video>',
      },
    );
    final first = Completer<bool>();
    final base = s.request([rule('alternate')]);
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: s.lifecycle,
        rules: base.rules,
        work: base.work,
        episode: base.episode,
        budgetConfig: const StreamOpenBudgetConfig(outputTimeout: Duration(milliseconds: 50)),
        httpClient: client,
        leaseFactory: base.leaseFactory,
        open: (handoff) async {
          s.handoffs.add(handoff);
          if (s.handoffs.length == 1) return first.future;
          return true;
        },
      ),
    );
    expect(result.opened, isTrue);
    expect(result.stats.openAttempts, 2);
    expect(result.shardFailures, contains(StreamOpenShardFailure.outputTimeout));
    expect(s.handoffs.first.identity.sourceKey, isNot(s.handoffs.last.identity.sourceKey));
    expect(s.grants.map((e) => e.path), ['/one.mp4', '/two.mp4']);
    first.complete(true);
    await Future<void>.delayed(Duration.zero);
    await s.handoffs.last.release();
    expect(s.released, hasLength(2));
  });

  test('a reopened SQLite preference reaches the verified stream handoff', () async {
    final root = await Directory.systemTemp.createTemp('pref_play');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    var repo = await SqliteLibraryRepository.open(data);
    addTearDown(() async {
      await repo.close();
      await root.delete(recursive: true);
    });
    final writer = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
    final rules = [rule('normal'), rule('preferred')];
    final initial = StreamRuleBindingSnapshot(rules: [
      for (final r in rules) StreamRuleStoredRule(document: r.document, enabled: true, compiled: r),
    ]);
    await writer.confirm(writer.previewFrom(null, StreamSourceSnapshotAggregate.empty().copyWith(ruleBinding: initial)));
    final base = (await writer.read())!;
    final chosen = base.top!.enabledSources.last;
    await writer.savePreference('work-id', chosen.ruleId, chosen.version, base: base, current: () => true);
    writer.cache.dispose();
    await repo.close();
    repo = await SqliteLibraryRepository.open(data);
    final reader = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
    addTearDown(reader.cache.dispose);
    final s = Scenario(), player = _Player();
    final r = s.request([for (final row in (await reader.read())!.top!.enabledSources) row.compiled]);
    expect(r.rules.first.document.id, isNot(chosen.ruleId));
    final binding = player.binding = StreamSessionBinding(
      coordinator: player,
      onFeedback: (_) {},
      httpClient: s.client,
      leaseFactory: r.leaseFactory,
      preferredRuleForWork: (id) async =>
          (await reader.read())!.aggregate.workPreferences['workPreferredRule:$id'] as String?,
    );
    addTearDown(binding.dispose);
    final intent = StreamPlayIntent(workId: 'work-id', chapters: [_chapter(r)], selectedEpisode: r.episode, rules: r.rules);
    expect((await binding.play(intent)).opened, isTrue);
    expect(s.client.requests.first.host, 'preferred.example.test');
    expect(player.opened.single.endpointId, 'stream-rule:${chosen.ruleId}');
  });

  test('work preference promotes the matching enabled rule and permits fallback', () async {
    final s = Scenario(), player = _Player();
    final r = s.request([rule('normal'), rule('preferred')]);
    final binding = player.binding = StreamSessionBinding(
      coordinator: player,
      onFeedback: (_) {},
      httpClient: s.client,
      leaseFactory: r.leaseFactory,
      preferredRuleForWork: (id) async => id == 'work-id' ? r.rules.last.document.id : null,
    );
    addTearDown(binding.dispose);
    final intent = StreamPlayIntent(workId: 'work-id', chapters: [_chapter(r)], selectedEpisode: r.episode, rules: r.rules);
    s.client.page = (u) => u.host.startsWith('preferred.') ? '<html/>' : _video;
    final result = await binding.play(intent).timeout(const Duration(seconds: 2));
    expect(s.client.requests.first.host, 'preferred.example.test');
    expect(result.opened, isTrue);
    expect(player.opened.single.endpointId, 'stream-rule:${r.rules.first.document.id}');
  });

  test('unprobed WebView cannot stretch the total deadline', () async {
    final s = Scenario(), player = _Player();
    final r = s.request([rule('stuck'), rule('web', web: true)]);
    final gate = Completer<void>();
    s.client.wait = (_) => gate.future;
    final binding = player.binding = StreamSessionBinding(
      coordinator: player,
      onFeedback: (_) {},
      httpClient: s.client,
      budgetConfig: const StreamOpenBudgetConfig(maxProbes: 1, totalTimeout: Duration(milliseconds: 60)),
    );
    addTearDown(binding.dispose);
    final result = await binding
        .play(StreamPlayIntent(workId: 'x', chapters: [_chapter(r)], selectedEpisode: r.episode, rules: r.rules))
        .timeout(const Duration(seconds: 1));
    expect(result.stats!.unattemptedCandidates, 1);
    expect(result.stats!.unfinishedCandidates, 1);
    expect(result.stats!.queriedCandidates, 1);
    gate.complete();
  });

  test('P0 stronger explicit season chapter beats an earlier bare number', () {
    final road = matchStreamChapterRoads(
      work: _second,
      confirmedSeasonNumber: 2,
      roads: [
        const StreamChapterRoad(roadIndex: 0, roadNumber: 1, roadName: 'main', chapterNames: ['1', '第二季 第1集']),
      ],
    ).single;
    expect(road.uniqueAllowedChapterIndex, 1);
  });

  test('P0 adjacent pair exposes mixed numbering even with absolute target missing', () {
    final road = matchStreamChapterRoads(
      work: const StreamEpisodeQuery(aliases: ['Example'], seasonNumber: 2, episodeNumber: 27, seasonEpisodeNumber: 2),
      confirmedSeasonNumber: 2,
      roads: [
        const StreamChapterRoad(roadIndex: 0, roadNumber: 1, roadName: 'main', chapterNames: ['1', '2', '26']),
      ],
    ).single;
    expect(road.uniqueAllowedChapterIndex, isNull);
    expect(road.tier, StreamMatchTier.ambiguousConfirm);
  });
}
