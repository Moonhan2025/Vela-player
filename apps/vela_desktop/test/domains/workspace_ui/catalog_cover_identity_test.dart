import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

import '../../control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine, kTestRuntimeConfig;

class _Miss implements AbortableBangumiSearchClient {
  final queries = <String>[];
  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String keyword, {Future<void>? abortTrigger}) async {
    queries.add(keyword);
    return const [];
  }
}

// A separately constructed IO client cannot see the injected matcher's miss.
// Answer its title lookup in memory. No socket, DNS lookup or proxy is used.
class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void forEach(void Function(String, List<String>) action) {
    action('content-type', ['application/json']);
  }
}

class _Reply extends StreamView<List<int>> implements HttpClientResponse {
  _Reply(List<int> bytes) : contentLength = bytes.length, super(Stream.value(bytes));
  @override
  final int contentLength;
  @override
  final headers = _Headers();
  @override
  int get statusCode => 200;
  @override
  bool get isRedirect => false;
  @override
  List<RedirectInfo> get redirects => const [];
  @override
  bool get persistentConnection => false;
  @override
  String get reasonPhrase => 'OK';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Post extends Fake implements HttpClientRequest {
  _Post(this.wire);
  final _Wire wire;
  @override
  final headers = _Headers();
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    final body = jsonDecode(await utf8.decoder.bind(stream).join()) as Map<String, Object?>;
    wire.keywords.add(body['keyword'] as String);
  }
  @override
  Future<HttpClientResponse> close() async => _Reply(utf8.encode(jsonEncode({
    'data': [{'id': 91001, 'name': wire.firstName, 'type': 2}],
  })));
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.isSetter ? null : super.noSuchMethod(invocation);
}

class _Wire extends Fake implements HttpClient {
  _Wire(this.firstName);
  final String firstName;
  final keywords = <String>[];
  final calls = <String>[];
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    calls.add('$method ${url.path}');
    if (method == 'POST' && url.path == '/v0/search/subjects') return _Post(this);
    throw const SocketException('unexpected unconfigured request');
  }
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.isSetter ? null : super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = 'emby:fixture:signal';
  final now = DateTime.utc(2026);
  for (final (title, first) in [('Signal Emby', 'Unrelated Art'),
      ('Cobalt Orbit', 'Cobalt Orbit Season 1'), ('Silver Track', 'Silver Track')]) {
    test('a search hit ($first) cannot supply an unverified season 2 cover', () async {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false,
          initial: const VelaNetworkSettings(proxyMode: VelaProxyMode.direct));
      final wire = _Wire(first);
      await HttpOverrides.runZoned(() async {
        final root = await Directory.systemTemp.createTemp('vela_cover_identity_');
        addTearDown(() => root.delete(recursive: true));
        final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
        final repo = await SqliteLibraryRepository.open(data);
        addTearDown(repo.close);
        LibrarySeriesRecord series({String? cover, String? subject}) => LibrarySeriesRecord(
          canonicalId: id, displayTitle: title, coverUri: cover, createdAt: now, updatedAt: now,
          externalIds: {'bangumi': ?subject},
        );
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'fixture', displayName: 'Emby',
              protocol: MediaSourceProtocol.emby, kind: MediaSourceKind.privateCloud,
              baseUri: Uri.parse('https://fixture.invalid')));
          await tx.putSeries(series());
          for (final ep in [9, 10, 11]) {
            final key = 's02e${ep.toString().padLeft(2, '0')}';
            await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: key,
                episodeNumber: ep, seasonNumber: 2, title: key, updatedAt: now,
                durationMs: 165000, lastPositionMs: ep == 9 ? 45000 : 0,
                lastWatchedAt: ep == 9 ? now : null));
            await tx.putSourceItem(SourceItemRef(endpointId: 'fixture', providerItemId: 'item$ep',
                kind: MediaSourceKind.privateCloud, seriesCanonicalId: id, episodeKey: key));
          }
        });
        final search = _Miss();
        final history = LocalWatchHistoryStore(stateFilePath: data.child('state.json'), repository: repo);
        final controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig, playerBackend: ControlCenterFakePlayerBackend(),
          qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: history, settingsStore: AppSettingsStore(persistToDisk: false),
          bangumiSearchClient: search, titleMatcher: BangumiTitleMatcher(client: search,
              overrideStore: history, manualBindingStore: history, minRequestInterval: Duration.zero),
          catalogRepository: repo, credentialStore: MemoryCredentialStore(), dataDir: data,
          thumbCache: RecentThumbCache(dataDir: data,
              coverClient: MockClient((_) async => http.Response('', 404))),
        );
        addTearDown(controller.dispose);
        final shell = WorkspaceShellCoordinator(controller: controller,
            appearanceStore: AppearanceStore(file: File(data.child('appearance.json'))),
            allowRemoteCoverFetch: true, allowFrameExtraction: false);
        addTearDown(shell.dispose);
        shell.selectTab(WorkspaceTab.library);
        await shell.refresh();
        shell.markSeriesVisible([id]);
        while (shell.hasPendingMedia) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        // A new client shares the production search budget. Its in-memory probe
        // queues behind earlier title searches, even those still awaiting a turn.
        const probe = 'Queue Marker';
        final client = HttpBangumiSearchClient();
        try {
          expect((await client.searchAnime(probe)).single.id, 91001);
        } finally {
          client.close();
        }
        await pumpEventQueue();

        void checkUnmatched() {
          final card = shell.libraryItems.single;
          expect(card.matchStatus, WorkspaceMatchStatus.unmatched);
          expect(card.discoverySubject, isNull);
          expect(card.remoteCoverUrl, isNull, reason: '${wire.calls} ${wire.keywords} → $first');
          expect(card.posterFile, isNull);
          expect(WorkspaceLibraryFilter.noCoverOnly.accepts(card), isTrue);
          expect(shell.continueItems.single.remoteCoverUrl, isNull);
        }
        checkUnmatched();
        expect(search.queries, isNotEmpty);
        expect(wire.keywords, [probe]);
        await shell.refresh();
        checkUnmatched();

        Future<void> change(LibrarySeriesRecord next) async {
          await repo.catalogTransaction((tx) => tx.putSeries(next));
          await shell.refresh();
        }
        const supplied = 'https://fixture.invalid/Items/signal/Images/Primary';
        await change(series(cover: supplied));
        expect(shell.libraryItems.single.matchStatus, WorkspaceMatchStatus.unmatched);
        expect(shell.libraryItems.single.remoteCoverUrl, supplied);
        expect(shell.continueItems.single.remoteCoverUrl, supplied);
        await change(series(subject: '92002'));
        expect(shell.libraryItems.single.matchStatus, WorkspaceMatchStatus.matched);
        expect(shell.libraryItems.single.discoverySubject?.id, 92002);
        expect(shell.libraryItems.single.remoteCoverUrl, endsWith('/subjects/92002/image?type=large'));
        await change(series());
        checkUnmatched();
        expect(wire.calls, ['POST /v0/search/subjects']);
      }, createHttpClient: (_) => wire);
    });
  }
}
