import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

final _tokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData(useMaterial3: true),
  home: VelaAppearanceScope(
    tokens: _tokens,
    child: Scaffold(body: child),
  ),
);

http.Response _json(Object body) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  200,
  headers: const <String, String>{'content-type': 'application/json'},
);

Map<String, Object?> _k1RuleJson(
  String name, {
  String version = '1',
}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'api': '10',
      'type': 'anime',
      'baseURL': 'https://$name.example.invalid/',
      'enabled': true,
      'muliSources': true,
      'useWebview': false,
      'useNativePlayer': true,
      'searchURL': 'https://$name.example.invalid/find?q=@keyword',
      'searchList': '//article',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//section',
      'chapterResult': '//a',
      'userAgent': '',
    };

void main() {
  late Directory root;
  late SqliteLibraryRepository repo;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-source-return-');
    repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}));
  });
  Future<void> seed() async {
    final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => repo);
    final collection = addSourceRepository(
      StreamSourceCollectionSnapshot.empty(), repositoryId: 'repo',
      upstreamId: 'https://sources.example.invalid/', name: 'Fixture');
    final ticket = binding.previewFrom(null, StreamSourceSnapshotAggregate(
      ruleBinding: StreamRuleBindingSnapshot.empty(), collection: collection));
    expect((await binding.confirm(ticket)).outcome, StreamRuleSnapshotSaveOutcome.added);
  }
  tearDown(() async {
    await repo.close();
    await root.delete(recursive: true);
  });

  for (final action in ['back', 'initial', 'continue', 'cancel', 'unsaved', 'late', 'invalid']) {
    testWidgets('detail source $action keeps selected chapter', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final plays = <StreamPlayIntent>[];
      if (action != 'unsaved' && action != 'initial') await tester.runAsync(seed);
      final delayed = Completer<String?>();
      const a = BangumiSubjectCandidate(id: 8, name: 'A', nameCn: '', episodeCount: 36);
      const b = BangumiSubjectCandidate(id: 9, name: 'B', nameCn: '', episodeCount: 36);
      final controller = StreamWorkspaceController();
      final client = MockClient((request) async {
        if (request.url.path == '/v0/episodes') {
          final id = int.parse(request.url.queryParameters['subject_id']!);
          return _json({'total': 36, 'data': [
            for (var n = 1; n <= 36; n++)
              {'id': id * 100 + n, 'type': 0, 'sort': n, 'name': 'Episode $n'}
          ]});
        }
        return _json({'data': <Object>[], 'total': 0});
      });
      Future<void> pump() async {
        for (var i = 0; i < 50; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 4)));
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> tap(String name) async {
        await tester.ensureVisible(key(name));
        await tester.pump();
        await tester.tap(key(name));
        await pump();
      }

      final rule = jsonEncode(_k1RuleJson('Fixture'));
      try {
        await tester.pumpWidget(_host(StreamWorkspace(
          controller: controller,
          onClose: () {},
          repositoryResolver: () async => repo,
          storeFactory: () => BangumiDiscoveryStore(
            client: HttpBangumiSearchClient(client: client)),
          pasteDirectRuleText: () async {
            if (action == 'late') return delayed.future;
            return action == 'invalid' ? '{' : rule;
          },
          onPlayIntent: (intent) async => plays.add(intent),
        )));
        await pump();
        controller.openSubject(a);
        await pump();
        WorkDetailViewState detail() => tester.state(find.byType(WorkDetailView));
        final state = detail();
        expect(state.widget.enabledOnlineSourceCount, 0);
        final generation = state.widget.model.generation;
        final workId = state.widget.model.workId;
        final episode = state.widget.model.allChapters.elementAt(1);
        state.tapChapter(episode);
        final season = state.selectedSeasonKey;
        state.scrollController.jumpTo(80);
        await pump();
        final scroll = state.currentScrollOffset;
        expect(scroll, greaterThan(0));
        expect(plays, isEmpty);
        unawaited(state.handleAddPlaySource());
        unawaited(state.handleAddPlaySource());
        await pump();
        expect(find.byType(StreamRepositoryBindingView), findsOneWidget);
        if (action == 'cancel') {
          await tap('repository-cancel-missing');
          await tap('stream-workspace-back-rules');
        } else if (action == 'unsaved') {
          expect(controller.handleEscape(), isTrue);
        } else {
          if (action == 'initial') {
            expect(key('repository-source-state-noConfiguration'), findsOneWidget);
            await tap('stream-sources-tab-manage');
          } else {
            await tap('repository-add-and-continue');
          }
          await tap('repository-direct-paste');
          if (action == 'late') {
            controller.openSubject(b);
            await pump();
            expect(detail().widget.model.workId, 'bangumi:9');
            controller.openSubject(a);
            await pump();
            delayed.complete(rule);
            await pump();
            expect(detail().widget.model.generation, greaterThan(generation));
            expect(key('repository-direct-preview'), findsNothing);
            expect(detail().widget.enabledOnlineSourceCount, 0);
            expect(plays, isEmpty);
            return;
          }
          if (action == 'invalid') {
            expect(key('repository-result-stage'), findsNothing);
            expect(controller.handleEscape(), isTrue);
          } else {
            await tap('repository-direct-confirm');
            await pump();
            expect(key('repository-result-stage'), findsOneWidget);
            expect(plays, isEmpty);
            if (action == 'continue') {
              final go = tester.widget<StreamRepositoryBindingView>(
                find.byType(StreamRepositoryBindingView)).onContinueOriginalIntent!;
              go();
              go();
            } else {
              await tap('repository-result-done');
              if (action == 'back') {
                await tap('stream-workspace-back-rules');
              } else {
                expect(controller.handleEscape(), isTrue);
              }
            }
          }
        }
        await pump();
        await pump();
        expect(detail(), same(state));
        expect(state.widget.model.workId, workId);
        expect(state.widget.model.generation, generation);
        expect(state.selectedSeasonKey, season);
        expect(state.selectedChapterKey, episode.chapterKey);
        expect(state.currentScrollOffset, scroll);
        expect(plays, hasLength(action == 'continue' ? 1 : 0));
        if (plays.isNotEmpty) {
          expect(plays.single.selectedEpisode.episodeKey, episode.chapterKey);
          expect(plays.single.rules.single.document.name, 'Fixture');
        }
        final saved = action == 'back' || action == 'continue' || action == 'initial';
        expect(state.widget.enabledOnlineSourceCount, saved ? 1 : 0);
        expect(state.selectedChapter!.sources, hasLength(saved ? 1 : 0));
        if (saved) expect(state.selectedChapter!.sources.single.displayName, 'Fixture');
        if (action == 'cancel') {
          expect(find.textContaining('已取消添加播放来源'), findsOneWidget);
        } else {
          expect(find.textContaining('已取消'), findsNothing);
          expect(find.textContaining('添加播放来源失败'), findsNothing);
        }
        if (saved && action != 'continue') {
          expect(find.textContaining('已保存播放来源'), findsOneWidget);
        } else if (action == 'unsaved' || action == 'invalid') {
          expect(find.text('已返回原位置。'), findsOneWidget);
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        // Let writes initiated in fake time drain before real-time teardown.
        var done = false;
        await tester.runAsync(() async {
          unawaited(repo.flush().then((_) => done = true));
        });
        for (var n = 0; !done && n < 50; n++) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 4)));
        }
        expect(done, isTrue);
        await pump();
      }
    });
  }
}
