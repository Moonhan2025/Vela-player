import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import '../catalog_metadata/fixtures/episode_catalog.dart' show page;

import '../playback_orchestrator/fixtures/direct_probe.dart'
    show directProbeFixtures;

void main() {
  group('SQLite preference receipt', () {
    late Directory dir;
    late SqliteLibraryRepository repo;
    late StreamSourceSnapshotBinding binding;
    late StreamSourceSnapshotDocument base;
    late String id, version;
    const key = 'workPreferredRule:bangumi:12';
    const scope = kStreamSourceSnapshotScopeKey;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('pref');
      repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
      );
      binding = StreamSourceSnapshotBinding(
        repositoryResolver: () async => repo,
      );
      final importer = StreamRuleBindingController(
        readSnapshot: binding.readRuleSnapshot,
        writeSnapshot: binding.writeRuleSnapshot,
      );
      await importer.initialize();
      importer.previewImport([
        for (final host in ['alpha', 'beta'])
          jsonEncode(
            directProbeFixtures.rule(name: host, host: host, webview: true),
          ),
      ]);
      expect(await importer.confirmImport(), isTrue);
      importer.dispose();
      base = (await binding.read())!;
      final enabled = base.top!.enabledSources;
      expect(enabled, hasLength(2));
      id = enabled.last.ruleId;
      version = enabled.last.version;
    });
    tearDown(() async {
      binding.cache.dispose();
      await repo.close();
      await dir.delete(recursive: true);
    });
    Future<void> save({
      StreamSourceSnapshotBinding? via,
      String? revision,
      String? target,
      String? expected,
      bool active = true,
      StreamSourceSnapshotDocument? from,
    }) => (via ?? binding).savePreference(
      'bangumi:12',
      target ?? id,
      expected ??
          base.top!.enabledSources
              .where((s) => s.ruleId == target)
              .firstOrNull
              ?.version ??
          version,
      base: from ?? base,
      current: () => active,
      revision: revision,
    );

    test('closed, changed, disabled or invalid targets do not write', () async {
      for (final attempt in [
        () => save(active: false),
        () => save(revision: 'old'),
        () => save(target: 'absent'),
        () => save(expected: 'old'),
      ]) {
        await expectLater(attempt(), throwsA(PreferenceIssue.changed));
      }
      final unavailable = StreamSourceSnapshotBinding(
        repositoryResolver: () async => null,
      );
      await expectLater(
        save(via: unavailable),
        throwsA(PreferenceIssue.unavailable),
      );
      expect((await binding.read())!.snapshotId, base.snapshotId);
      expect(await repo.listStreamRuleSnapshots(scope), hasLength(1));
    });
    test(
      'stale editor never rewrites winner, even after another passive read',
      () async {
        final other = base.top!.enabledSources.first.ruleId;
        await save(target: other);
        final first = (await binding.read())!;
        expect(first.aggregate.workPreferences[key], other);
        await expectLater(save(), throwsA(PreferenceIssue.changed));
        await save(target: other, from: first);
        expect((await binding.read())!.snapshotId, first.snapshotId);
        expect(await repo.listStreamRuleSnapshots(scope), hasLength(2));
      },
    );
    for (final mode in ['empty', 'error', 'other profile', 'newer revision']) {
      test(
        'committed but $mode on readback cannot confirm or duplicate',
        () async {
          var reads = 0;
          final other = await Directory.systemTemp.createTemp('other');
          final foreign = await SqliteLibraryRepository.open(
            VelaDataDir.resolve({'LOCALAPPDATA': other.path}),
          );
          addTearDown(() async {
            await foreign.close();
            await other.delete(recursive: true);
          });
          final fault = StreamSourceSnapshotBinding(
            repositoryResolver: () async {
              if (++reads == 1) return repo;
              if (mode == 'empty') return null;
              if (mode == 'error') throw StateError('readback');
              if (mode == 'other profile') return foreign;
              final first = (await binding.read())!;
              await binding.confirm(
                binding.previewFrom(
                  first,
                  first.aggregate.copyWith(
                    workPreferences: {
                      ...first.aggregate.workPreferences,
                      'other': true,
                    },
                  ),
                ),
              );
              return repo;
            },
          );
          await expectLater(save(via: fault), throwsA(PreferenceIssue.unknown));
          expect(reads, 2);
          final actual = (await binding.read())!;
          expect(actual.aggregate.workPreferences[key], id);
          await save(from: actual);
          expect(
            await repo.listStreamRuleSnapshots(scope),
            hasLength(mode == 'newer revision' ? 3 : 2),
          );
          expect(await foreign.listStreamRuleSnapshots(scope), isEmpty);
          fault.cache.dispose();
        },
      );
    }
    test(
      'two contenders from one revision produce a single confirmed writer',
      () async {
        final ids = [base.top!.enabledSources.first.ruleId, id];
        final results = await Future.wait([
          for (final candidate in ids)
            save(target: candidate).then(
              (_) => candidate,
              onError: (Object error) {
                expect(error, PreferenceIssue.changed);
                return '';
              },
            ),
        ]);
        expect(
          (await binding.read())!.aggregate.workPreferences[key],
          results.where((x) => x.isNotEmpty).single,
        );
        expect(await repo.listStreamRuleSnapshots(scope), hasLength(2));
      },
    );
  });
  for (final panel in [true, false]) {
    for (final mode in [
      'save',
      'conflict',
      if (panel) 'twice',
      if (!panel) 'cancel',
    ]) {
      final conflict = mode == 'conflict';
      testWidgets(
        'actual ${panel ? "probe" : "picker"} receipt across reopen, $mode',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1280, 920));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final root = Directory.systemTemp.createTempSync('ui_pref');
          final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
          late SqliteLibraryRepository repo;
          late StreamSourceSnapshotBinding binding;
          late StreamSourceSnapshotDocument seen;
          final client = directProbeFixtures.client(
            (r) async => StreamRuleHttpResult.success(
              StreamRuleTransportResponse(
                statusCode: 200,
                finalUri: r.uri,
                bodyText: r.uri.path.endsWith('/search')
                    ? "<root><li class='hit'><span class='name'>Test Show</span><a href='/work/2'>go</a></li></root>"
                    : "<root><div class='road'><a href='/play/7'>第7集</a></div></root>",
              ),
            ),
          );
          await tester.runAsync(() async {
            repo = await SqliteLibraryRepository.open(data);
            binding = StreamSourceSnapshotBinding(
              repositoryResolver: () async => repo,
            );
            final rules = StreamRuleBindingController(
              readSnapshot: binding.readRuleSnapshot,
              writeSnapshot: binding.writeRuleSnapshot,
            );
            await rules.initialize();
            rules.previewImport([
              jsonEncode(
                directProbeFixtures.rule(
                  name: 'Rule',
                  host: 'alpha',
                  webview: true,
                ),
              ),
              if (mode == 'twice')
                jsonEncode(
                  directProbeFixtures.rule(
                    name: 'Beta',
                    host: 'beta',
                    webview: true,
                  ),
                ),
            ]);
            expect(await rules.confirmImport(), isTrue);
            rules.dispose();
            seen = (await binding.read())!;
          });
          addTearDown(() async {
            binding.cache.dispose();
            await repo.close();
            await root.delete(recursive: true);
          });
          final id = seen.top!.enabledSources.first.ruleId;
          final second = seen.top!.enabledSources.last.ruleId;
          final controller = StreamWorkspaceController()
            ..openSubject(
              const BangumiSubjectCandidate(
                id: 12,
                name: 'Test Show',
                nameCn: '',
              ),
            );
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: StreamWorkspace(
                  controller: controller,
                  repositoryResolver: () async => repo,
                  sourceProbePool: StreamSourceProbePool(httpClient: client),
                  storeFactory: () => BangumiDiscoveryStore(
                    client: HttpBangumiSearchClient(
                      client: MockClient(
                        (r) async => r.url.path.endsWith('/episodes')
                            ? page(7)
                            : http.Response('', 404),
                      ),
                    ),
                  ),
                  onPlayRequest: (_) {},
                ),
              ),
            ),
          );
          Future<void> tick() async {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 8)),
            );
            await tester.pump(const Duration(milliseconds: 35));
          }

          Future<void> until(bool Function() ready, String label) async {
            for (var i = 0; i < 120 && !ready(); i++) {
              await tick();
            }
            expect(ready(), isTrue, reason: label);
          }

          try {
            final state = tester.state<StreamNavigationState>(
              find.byType(StreamWorkspace),
            );
            await until(
              () =>
                  state.workModel?.allChapters.any(
                    (e) => e.sources.isNotEmpty,
                  ) ==
                  true,
              'available chapter',
            );
            for (var i = 0; i < 10; i++) {
              await tick();
            }
            final menu = find.byKey(ValueKey('work-source-probe-menu-$id'));
            final scope = find.byKey(
              const ValueKey('work-detail-scope-workPreference'),
            );
            if (panel) {
              unawaited(state.openWorkSourceProbeSheet());
            } else {
              final detail = tester.state<WorkDetailViewState>(
                find.byType(WorkDetailView),
              );
              unawaited(
                detail.openSourcePicker(state.workModel!.allChapters.first),
              );
            }
            if (mode == 'cancel') {
              tester
                  .state<WorkDetailViewState>(find.byType(WorkDetailView))
                  .selectSeason(state.workModel!.seasons.first);
              for (var i = 0; i < 25; i++) {
                await tick();
              }
              expect(scope, findsNothing);
              expect(state.workPreferredRuleIds, isEmpty);
              return;
            }
            await until(
              () => (panel ? menu : scope).evaluate().isNotEmpty,
              'source picker action',
            );
            for (var i = 0; i < 9; i++) {
              await tick();
            }
            if (conflict) {
              // Drive the same repository tail in the widget clock. Waiting on
              // it inside runAsync would stop its pending UI microtasks.
              StreamRuleSnapshotSaveOutcome? committed;
              unawaited(
                binding
                    .confirm(
                      binding.previewFrom(
                        seen,
                        seen.aggregate.copyWith(
                          workPreferences: {'winner': true},
                        ),
                      ),
                    )
                    .then((result) {
                      committed = result.outcome;
                    }),
              );
              await until(() => committed != null, 'concurrent editor commit');
              expect(committed, StreamRuleSnapshotSaveOutcome.added);
            }
            await tester.tap(panel ? menu : scope);
            for (var i = 0; i < 12; i++) {
              await tick();
            }
            await tester.tap(
              panel
                  ? find.text('设为本作品偏好来源')
                  : find.byKey(const ValueKey('work-detail-source-confirm')),
            );
            for (var i = 0; i < 35; i++) {
              await tick();
            }
            if (conflict) {
              expect(state.workPreferredRuleIds, isEmpty);
              expect(find.textContaining('已变更'), findsWidgets);
            } else {
              expect(state.workPreferredRuleIds.values, contains(id));
              expect(find.text(panel ? '偏好' : '已保存本作品偏好来源'), findsWidgets);
            }
            if (mode == 'twice') {
              final beta = find.byKey(
                ValueKey('work-source-probe-menu-$second'),
              );
              await tester.tap(beta);
              for (var i = 0; i < 12; i++) {
                await tick();
              }
              await tester.tap(find.text('设为本作品偏好来源'));
              await until(
                () => state.workPreferredRuleIds.values.contains(second),
                'preference B',
              );
            }
            final work = state.workModel!.workId;
            await tester.pumpWidget(const SizedBox());
            for (var i = 0; i < 3; i++) {
              await tick();
            }
            await tester.runAsync(() async {
              await repo.close();
              repo = await SqliteLibraryRepository.open(data);
              final saved = (await binding.read())!.aggregate.workPreferences;
              expect(
                saved,
                conflict
                    ? {'winner': true}
                    : {'workPreferredRule:$work': second},
              );
              expect(
                await repo.listStreamRuleSnapshots(
                  kStreamSourceSnapshotScopeKey,
                ),
                hasLength(mode == 'twice' ? 3 : 2),
              );
            });
          } finally {
            await tester.pumpWidget(const SizedBox());
            for (var i = 0; i < 4; i++) {
              await tick();
            }
            await tester.runAsync(repo.close);
          }
        },
      );
    }
  }
  testWidgets(
    'probe without a durable binding never acknowledges a preference',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = directProbeFixtures.store();
      final rules = StreamRuleBindingController(
        readSnapshot: store.readRuleSnapshot,
        writeSnapshot: store.writeRuleSnapshot,
      );
      await rules.initialize();
      rules.previewImport([
        jsonEncode(
          directProbeFixtures.rule(name: 'Rule', host: 'alpha', webview: true),
        ),
      ]);
      expect(await rules.confirmImport(), isTrue);
      rules.dispose();
      final before = await store.readRuleSnapshot();
      final client = directProbeFixtures.client(
        (r) async => StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 200,
            finalUri: r.uri,
            bodyText: "<root><li class='hit'><span class='name'>Test Show</span><a href='/work/2'>go</a></li></root>",
          ),
        ),
      );
      final controller = StreamWorkspaceController()
        ..openSubject(
          const BangumiSubjectCandidate(id: 12, name: 'Test Show', nameCn: ''),
        );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StreamWorkspace(
              controller: controller,
              workspaceStore: store,
              sourceProbePool: StreamSourceProbePool(httpClient: client),
              storeFactory: () => BangumiDiscoveryStore(
                client: HttpBangumiSearchClient(
                  client: MockClient((_) async => http.Response('', 404)),
                ),
              ),
              onPlayRequest: (_) {},
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
      }

      await settle();
      final state = tester.state<StreamNavigationState>(
        find.byType(StreamWorkspace),
      );
      unawaited(state.openWorkSourceProbeSheet());
      await settle();
      final sheet = tester.widget<WorkSourceProbeSheet>(
        find.byType(WorkSourceProbeSheet),
      );
      final id = sheet.rules.single.document.id;
      await tester.tap(find.byKey(ValueKey('work-source-probe-menu-$id')));
      await settle();
      await tester.tap(find.text('设为本作品偏好来源'));
      await settle();
      expect(await store.readRuleSnapshot(), before);
      expect(find.text('偏好'), findsNothing);
      expect(state.workPreferredRuleIds, isEmpty);
      expect(find.textContaining('未保存'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await settle();
    },
  );
}
