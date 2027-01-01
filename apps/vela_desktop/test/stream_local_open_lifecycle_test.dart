import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

const String _seriesId = 'bangumi:8';
const String _chapter1Key = 'bangumi:8:ep:801';

const MediaItem _localEpisode = MediaItem(
  id: 'local-ep-1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Local Show - 01.mkv',
  locator: 'Local Show - 01.mkv',
);

const List<TrackInfo> _videoTrack = <TrackInfo>[
  TrackInfo(id: '1', type: TrackType.video, isSelected: true),
];

String _searchBody(String title, String href) =>
    "<root><li class='hit'><span class='name'>$title</span>"
    '<a href="$href">x</a></li></root>';

String _chapterBody(String episodeName) =>
    '<root>'
    '<div class="road" data-road="线路一">'
    '<a href="/r1/play/1">$episodeName</a>'
    '</div>'
    '<div class="road" data-road="线路二">'
    '<a href="/r1/play/2">$episodeName</a>'
    '</div>'
    '</root>';

StreamRuleHttpResult _ok(String body, {String? finalUri}) =>
    StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: finalUri == null ? null : Uri.parse(finalUri),
      ),
    );

Map<String, Object?> _rulePayload({
  required String name,
  required String host,
}) => <String, Object?>{
  'name': name,
  'version': '7',
  'enabled': true,
  'baseUrl': 'https://$host.example.test',
  'searchMode': 'xpath',
  'searchURL': '/r1/search?q=@keyword',
  'searchList': "//li[@class='hit']",
  'searchName': ".//span[@class='name']/text()",
  'searchResult': './/a/@href',
  'chapterMode': 'xpath',
  'chapterRoads': "//div[@class='road']",
  'chapterResult': './a',
  'userAgent': 'VelaFixture/1.0',
};

CompiledStreamRule _compileRule({required String name, required String host}) {
  final entry = const StreamRuleImporter()
      .importPayload(_rulePayload(name: name, host: host))
      .entries
      .single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.compiled == null) {
    throw StateError('Invalid fixture rule');
  }
  return entry.compiled!;
}

final class _RuleServer implements StreamRuleHttpClient {
  final List<StreamRuleTransportRequest> requests =
      <StreamRuleTransportRequest>[];
  Completer<void>? gate;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    requests.add(request);
    final pending = gate;
    if (pending != null) {
      await pending.future;
    }
    if (cancellation.isCancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    final uri = request.uri;
    final path = uri.path;
    if (path.endsWith('/search')) {
      return _ok(
        _searchBody('Target Work 第二季', '/r1/work/1'),
        finalUri: uri.toString(),
      );
    }
    if (path.endsWith('/work/1')) {
      return _ok(_chapterBody('第二季 第1集'), finalUri: uri.toString());
    }
    if (path.contains('/play/')) {
      return _ok(
        '<video src="/media/alpha.m3u8"></video>',
        finalUri: uri.toString(),
      );
    }
    return const StreamRuleHttpResult.failure(
      StreamFetchStatus.httpError,
      statusCode: 404,
    );
  }
}

StreamPlayAssetEvidence _strongEvidence(StreamMediaLeaseGrant grant) =>
    StreamPlayAssetEvidence(
      strongEtag: '"etag-1"',
      etagOrigin: grant.mediaUri.origin,
      etagResourcePath: grant.mediaUri.path,
      confirmedBindingRevision: 'binding-1',
    );

final class _RecordingLeases {
  Completer<void>? releaseGate;
  int issued = 0;
  int releaseCalls = 0;
  final List<int> released = <int>[];

  Future<StreamPlayIssuedLease> open(
    StreamMediaLeaseGrant grant, {
    required StreamTransport transport,
    required StreamAddressPolicy addressPolicy,
    required StreamRequestCancellation cancellation,
  }) async {
    final index = ++issued;
    return StreamPlayIssuedLease(
      uri: Uri.parse(
        'http://127.0.0.1:${4100 + index}/session-$index/media.m3u8',
      ),
      evidence: _strongEvidence(grant),
      release: () async {
        releaseCalls += 1;
        released.add(index);
        final gate = releaseGate;
        if (gate != null) {
          await gate.future;
        }
      },
    );
  }
}

StreamPlayChapter _chapter() {
  final logical = LogicalEpisodeKey(_seriesId, _chapter1Key);
  return StreamPlayChapter(
    episode: logical,
    query: StreamEpisodeQuery(
      aliases: const <String>['Target Work', 'Target Work CN'],
      seasonNumber: 2,
      kind: StreamEpisodeKind.episode,
      episodeNumber: 1,
      episodeTitle: '第二季 第1集',
    ),
    displayTitle: '第二季 第1集',
    seriesTitle: 'Target Work',
    seasonNumber: 2,
    episodeNumber: 1,
    duration: const Duration(minutes: 24),
  );
}

StreamPlayIntent _intent({required List<CompiledStreamRule> rules}) =>
    StreamPlayIntent(
      workId: _seriesId,
      chapters: <StreamPlayChapter>[_chapter()],
      selectedEpisode: LogicalEpisodeKey(_seriesId, _chapter1Key),
      rules: rules,
      autoSelectSource: true,
    );

PlaybackState _videoState(String uri) => PlaybackState(
  status: PlaybackStatus.playing,
  currentUri: uri,
  position: const Duration(milliseconds: 600),
  duration: const Duration(minutes: 24),
  tracks: _videoTrack,
);

Future<void> _waitUntil(
  bool Function() condition, {
  String reason = 'condition',
  Duration timeout = const Duration(seconds: 6),
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle([int milliseconds = 40]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<void> _ignore(Future<Object?> future) async {
  try {
    await future;
  } catch (_) {}
}

final class _Harness {
  _Harness._({
    required this.root,
    required this.repo,
    required this.backend,
    required this.leases,
    required this.server,
    required this.controller,
  });

  final Directory root;
  final SqliteLibraryRepository repo;
  final MultiSourceTestBackend backend;
  final _RecordingLeases leases;
  final _RuleServer server;
  final VelaPlayerController controller;

  static Future<_Harness> start() async {
    final root = await Directory.systemTemp.createTemp('vela-local-open-');
    final dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    final repo = await SqliteLibraryRepository.open(dataDir);
    final backend = MultiSourceTestBackend();
    final leases = _RecordingLeases();
    final server = _RuleServer();
    final controller = VelaPlayerController(
      playerBackend: backend,
      runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: repo,
      credentialStore: MemoryCredentialStore(),
      dataDir: dataDir,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
      streamHttpClient: server,
      streamLeaseFactory: leases.open,
      streamBudgetConfig: const StreamOpenBudgetConfig(
        queryTimeout: Duration(seconds: 2),
        resolveTimeout: Duration(seconds: 2),
        outputTimeout: Duration(seconds: 2),
        totalTimeout: Duration(seconds: 5),
        feedbackDelay: Duration(milliseconds: 50),
      ),
      streamClock: () => DateTime.utc(2026, 12, 17, 12),
    );
    await controller.initialize();
    return _Harness._(
      root: root,
      repo: repo,
      backend: backend,
      leases: leases,
      server: server,
      controller: controller,
    );
  }

  Future<void> openActiveStream(CompiledStreamRule rule) async {
    final before = backend.openRequests.length;
    final future = controller.openStreamPlay(
      _intent(rules: <CompiledStreamRule>[rule]),
    );
    await _waitUntil(
      () => backend.openRequests.length > before,
      reason: 'stream backend open',
    );
    backend.emitState(_videoState(backend.openRequests.last.uri));
    final result = await future.timeout(const Duration(seconds: 10));
    expect(result.opened, isTrue);
    expect(leases.issued, 1);
    expect(leases.releaseCalls, 0);
  }

  Future<void> close() async {
    controller.dispose();
    await _settle(10);
    await backend.dispose();
    await repo.close();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('local open publishes opening synchronously and waits for active stream release before backend open', () async {
    final h = await _Harness.start();
    final gate = Completer<void>();
    Future<void>? localOpen;
    try {
      final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
      await h.openActiveStream(rule);
      h.leases.releaseGate = gate;
      final opensBefore = h.backend.openRequests.length;

      localOpen = h.controller.openMediaItem(_localEpisode, showToast: false);
      await _waitUntil(
        () => h.leases.releaseCalls == 1,
        reason: 'active stream release start',
      );
      expect(h.controller.openingMediaNotifier.value.isOpening, isTrue);
      expect(h.backend.openRequests.length, opensBefore);

      gate.complete();
      await localOpen.timeout(const Duration(seconds: 10));
      expect(h.backend.openRequests.length, opensBefore + 1);
      expect(h.backend.openRequests.last.uri, _localEpisode.locator);
      expect(h.controller.openingMediaNotifier.value.isOpening, isFalse);
      expect(h.controller.mediaVisible, isTrue);
      expect(h.leases.releaseCalls, 1);
    } finally {
      if (!gate.isCompleted) gate.complete();
      h.leases.releaseGate = null;
      if (localOpen != null) await _ignore(localOpen);
      await h.close();
    }
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('manual cancel during stream release aborts local open without stale open or toast', () async {
    final h = await _Harness.start();
    final gate = Completer<void>();
    Future<void>? localOpen;
    Future<void>? closing;
    try {
      final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
      await h.openActiveStream(rule);
      h.leases.releaseGate = gate;
      final opensBefore = h.backend.openRequests.length;

      localOpen = h.controller.openMediaItem(_localEpisode, showToast: false);
      await _waitUntil(
        () => h.leases.releaseCalls == 1,
        reason: 'active stream release start',
      );
      expect(h.controller.openingMediaNotifier.value.isOpening, isTrue);
      closing = h.controller.closeCurrentMedia();

      gate.complete();
      await closing.timeout(const Duration(seconds: 10));
      await localOpen.timeout(const Duration(seconds: 10));
      expect(h.backend.openRequests.length, opensBefore);
      expect(h.controller.openingMediaNotifier.value.isOpening, isFalse);
      expect(h.controller.activeToast, isNull);
      expect(h.controller.mediaVisible, isFalse);
      expect(h.leases.releaseCalls, 1);
    } finally {
      if (!gate.isCompleted) gate.complete();
      h.leases.releaseGate = null;
      if (closing != null) await _ignore(closing);
      if (localOpen != null) await _ignore(localOpen);
      await h.close();
    }
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('local open supersedes a pending stream and late stale completion cannot open or toast', () async {
    final h = await _Harness.start();
    final gate = Completer<void>();
    h.server.gate = gate;
    final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
    final streamFuture = h.controller.openStreamPlay(
      _intent(rules: <CompiledStreamRule>[rule]),
    );
    Future<void>? localOpen;
    try {
      await _waitUntil(
        () => h.server.requests.isNotEmpty,
        reason: 'pending stream query',
      );

      localOpen = h.controller.openMediaItem(_localEpisode, showToast: false);
      expect(h.controller.openingMediaNotifier.value.isOpening, isTrue);
      await localOpen.timeout(const Duration(seconds: 10));
      expect(h.backend.openRequests, hasLength(1));
      expect(h.backend.openRequests.single.uri, _localEpisode.locator);
      expect(h.leases.issued, 0);

      gate.complete();
      h.server.gate = null;
      final streamResult = await streamFuture.timeout(
        const Duration(seconds: 10),
      );
      expect(streamResult.opened, isFalse);
      expect(
        streamResult.outcome,
        anyOf(StreamSessionOutcome.cancelled, StreamSessionOutcome.superseded),
      );
      await _settle(80);
      expect(h.backend.openRequests, hasLength(1));
      expect(h.leases.issued, 0);
      expect(h.controller.activeToast?.title, isNot('在线播放失败'));
      expect(h.controller.mediaVisible, isTrue);
    } finally {
      if (!gate.isCompleted) gate.complete();
      h.server.gate = null;
      if (localOpen != null) await _ignore(localOpen);
      await _ignore(streamFuture);
      await h.close();
    }
  }, timeout: const Timeout(Duration(seconds: 30)));
}
