import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_play/management_index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart'
    show StreamRepositoryFetchResponse;
import 'package:vela_desktop/src/storage/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/binding_state.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

const _url = 'https://repo-a.example.invalid/rules/index.json';
const _scope = kStreamSourceSnapshotScopeKey;

final class _Index implements StreamRepositoryFetcher {
  Completer<void>? review;
  bool reviewing = false;
  bool offline = false;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    if (review != null) {
      reviewing = true;
      await review!.future;
    }
    if (offline) {
      return StreamRepositoryFetchResponse.failure('timeout', 'fixture');
    }
    const entry = {
      'name': 'source01',
      'version': '1',
      'useNativePlayer': true,
      'antiCrawlerEnabled': false,
      'author': 'fixture-author',
      'lastUpdate': '2026-01-01',
    };
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: const {'content-type': 'application/json'},
      bodyBytes: utf8.encode(
        jsonEncode(
          uri.toString() == _url
              ? [entry]
              : {
                  ...entry,
                  'api': '10',
                  'type': 'anime',
                  'baseURL': 'https://source01.example.invalid/',
                  'muliSources': true,
                  'searchURL':
                      'https://source01.example.invalid/find?q=@keyword',
                  'searchList': '//article',
                  'searchName': '//a',
                  'searchResult': '//a',
                  'chapterRoads': '//section',
                  'chapterResult': '//a',
                },
        ),
      ),
      uri: uri,
    );
  }
}

enum _Case {
  resolver,
  cas,
  reread,
  early,
  conflict,
  throws,
  throwsAfterExternalWrite,
  management,
  readFailure,
  unavailable,
  dispose,
}

void main() {
  for (final install in [true, false]) {
    for (final scenario in _Case.values) {
      testWidgets('${install ? "install" : "subscribe"} ${scenario.name}', (
        t,
      ) async {
        await t.binding.setSurfaceSize(const Size(1200, 1500));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final root = (await t.runAsync(
          () => Directory.systemTemp.createTemp('vela-commit-'),
        ))!;
        final repo = (await t.runAsync(
          () => SqliteLibraryRepository.open(
            VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
          ),
        ))!;
        final release = Completer<void>();
        addTearDown(() async {
          if (!release.isCompleted) release.complete();
          await repo.close();
          await root.delete(recursive: true);
        });
        final external = StreamSourceSnapshotBinding(
          repositoryResolver: () async => repo,
        );
        addTearDown(external.cache.dispose);
        Future<StreamRuleSnapshotSaveOutcome> write(String value) async {
          final preview = await external.preview(
            (a) => a.copyWith(workPreferences: {'external': value}),
          );
          return (await external.confirm(preview!)).outcome;
        }

        expect(
          await t.runAsync(() => write('base')),
          StreamRuleSnapshotSaveOutcome.added,
        );
        Future<List<StreamRuleSnapshot>> snapshots() async =>
            (await t.runAsync(() => repo.listStreamRuleSnapshots(_scope)))!;
        final base = (await snapshots()).single;
        final index = _Index();
        var dispatch = false;
        var resolves = 0;
        var queued = false;
        var changes = 0;
        final throwsOnSave = scenario == _Case.throws ||
            scenario == _Case.throwsAfterExternalWrite;
        final externalWrite = scenario == _Case.conflict ||
            scenario == _Case.throwsAfterExternalWrite;
        Future<SqliteLibraryRepository?> resolve() async {
          if (!dispatch) return repo;
          resolves++;
          if (resolves == 1) {
            if (scenario == _Case.cas) {
              // The latest snapshot read queues in microtasks. Hold the
              // repository queue behind it, ahead of compare-and-save.
              Timer.run(
                () => unawaited(
                  repo.readSnapshot<void>((_) async {
                    queued = true;
                    await release.future;
                  }),
                ),
              );
            } else if (scenario != _Case.reread) {
              await release.future;
            }
            if (throwsOnSave) throw StateError('resolver failed');
          } else if (scenario == _Case.unavailable) {
            return null;
          } else if (resolves == 2) {
            if (scenario == _Case.reread) await release.future;
            if (scenario == _Case.readFailure) return null;
          }
          return repo;
        }

        Future<void> until(bool Function() ready) async {
          for (var i = 0; i < 150 && !ready(); i++) {
            await t.pump(const Duration(milliseconds: 10));
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 4)),
            );
          }
          await t.pump();
          expect(ready(), isTrue, reason: '$scenario resolves=$resolves');
        }

        await t.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: StreamRepositoryBindingView(
                  repositoryResolver: resolve,
                  onSaved: () => changes++,
                  repositoryFetcher: index,
                  repositoryCapabilities: const StreamRepositoryCapabilities(
                    supported: {'nativeplayer', 'xpath', 'api', 'mulisources'},
                    knownUnsupported: {},
                  ),
                ),
              ),
            ),
          ),
        );
        final state = t.state<RepositoryBindingState>(
          find.byType(StreamRepositoryBindingView),
        );
        StreamRepositoryView view() =>
            t.widget(find.byType(StreamRepositoryView));
        await until(() => !state.repoLoading);
        expect(state.repoDocument!.snapshotId, base.snapshotId);
        expect(changes, 0);
        Future<void> tap(String key) async {
          final finder = find.byKey(ValueKey('repository-$key'));
          await t.ensureVisible(finder);
          await t.tap(finder);
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
        }

        Future<void> accept() async {
          await t.pumpAndSettle();
          await tap('network-confirm');
        }

        if (install) {
          view().onReviewHttpsRepository!(_url);
          await accept();
          await tap('select-all-eligible');
          await tap('preview-selected');
          expect(state.repoInstallPreview?.qualifiedCount, 1);
        }
        final old = view();
        final review = index.review = Completer<void>();
        if (install) {
          old.onConfirmInstallPreview!();
        } else {
          old.onSubscribe!(_url);
          await accept();
        }
        await until(() => index.reviewing);
        final cancel = view().onCancelLoading!;
        final generation = state.repoGeneration;
        Future<void> nextReview() async {
          final before = changes;
          dispatch = false;
          index.reviewing = false;
          final next = index.review = Completer<void>();
          view().onReviewHttpsRepository!(_url);
          await accept();
          await until(() => index.reviewing);
          final token = state.repoCancellation;
          expect(token, isNotNull);
          cancel();
          expect(state.repoCancellation, same(token));
          view().onCancelLoading!();
          next.complete();
          await t.pump();
          expect(state.repoBusy, isFalse);
          expect(changes, before);
        }

        if (scenario == _Case.early) {
          cancel();
          review.complete();
          await t.pump();
          expect(state.repoErrorMessage, contains('未写入'));
          expect(state.repoBusy, isFalse);
          final current = (await snapshots()).single;
          expect(current.ruleVersion, base.ruleVersion);
          expect(current.rulesJson, base.rulesJson);
          expect(changes, 0);
          await nextReview();
          return;
        }
        dispatch = true;
        review.complete();
        await until(
          () => scenario == _Case.cas
              ? queued
              : resolves == (scenario == _Case.reread ? 2 : 1),
        );
        if (externalWrite) {
          state.health['source01'] = (
            status: SourceHealth.restricted,
            elapsedMs: 1,
            reason: '需要验证',
            restriction: null,
          );
          applyStreamSourceHealth(state.health);
          addTearDown(clearStreamRuleSessions);
          expect(streamRuleRestriction('source01'), isNotNull);
          StreamRuleSnapshotSaveOutcome? written;
          unawaited(write('external').then((value) => written = value));
          await until(() => written != null);
          expect(written, StreamRuleSnapshotSaveOutcome.added);
        }
        void Function()? check;
        if (scenario == _Case.dispose) {
          await t.pumpWidget(const SizedBox());
        } else {
          old.onCancelInstallPreview!();
          cancel();
          old.onConfirmInstallPreview!();
          await t.pump();
          final actual = state.repoGeneration;
          final during = view();
          check = () {
            expect(
              actual,
              generation,
              reason: 'late cancel must not advance generation',
            );
            expect(during.model.isLoading, isTrue);
            expect(during.model.loadingStageLabel, contains('保存'));
            expect(during.onCancelLoading, isNull);
            expect(during.onCancelInstallPreview, isNull);
            expect(during.onConfirmInstallPreview, isNull);
            expect(during.model.actionNoticeMessage, isNot(contains('未写入')));
          };
        }
        release.complete();
        await t.pump();
        if (scenario == _Case.resolver) await until(() => resolves >= 2);
        check?.call();
        if (scenario == _Case.dispose) {
          var saved = false;
          Future<void> verify() async {
            for (var i = 0; i < 50 && !saved; i++) {
              final latest = await repo.latestStreamRuleSnapshot(_scope);
              saved = latest != null && latest.snapshotId != base.snapshotId;
            }
          }

          unawaited(verify());
          await until(() => saved);
        }
        await until(() => !state.repoBusy);
        expect(state.repoCancellation, isNull);
        expect(state.repoLoadingStage, isNull);
        expect(t.takeException(), isNull);
        final rows = await snapshots();
        if (scenario == _Case.dispose) {
          expect(changes, 0);
          expect(rows, hasLength(2));
          return;
        }
        if (throwsOnSave || scenario == _Case.conflict) {
          expect(
            state.repoErrorMessage,
            contains(scenario == _Case.conflict ? '冲突' : '核实'),
          );
          expect(state.repoErrorMessage, isNot(contains('未写入')));
          expect(view().model.actionErrorMessage, state.repoErrorMessage);
          expect(rows, hasLength(scenario == _Case.throws ? 1 : 2));
          expect(state.repoDocument?.snapshotId, rows.first.snapshotId);
          if (externalWrite) {
            expect(rows.first.snapshotId, isNot(base.snapshotId));
            expect(state.repoAggregate.workPreferences['external'], 'external');
            expect(state.health, isEmpty);
            expect(streamRuleRestriction('source01'), isNull);
          }
          expect(state.repoInstallResult, isNull);
          expect(changes, 0);
          await nextReview();
          return;
        }
        expect(rows, hasLength(2));
        final saved = StreamSourceSnapshotCodec.decodeMap(rows.first.rules);
        expect(saved.collection.repositories, hasLength(1));
        expect(saved.workPreferences['external'], 'base');
        if (install) {
          expect(
            saved
                .collection
                .repositories
                .single
                .collections
                .single
                .items
                .single
                .name,
            'source01',
          );
        } else {
          expect(
            saved.workPreferences.keys.any(
              (k) => k.startsWith('subscription.'),
            ),
            isTrue,
          );
        }
        if (scenario == _Case.unavailable) {
          expect(resolves, 3);
          expect(state.repoErrorMessage, contains('已保存'));
          expect(state.repoErrorMessage, contains('核实'));
          expect(state.repoErrorMessage, isNot(contains('未写入')));
          expect(state.repoInstallResult, isNull);
          expect(state.repoPendingInstall, isNull);
          expect(changes, 0);
          await nextReview();
          return;
        }
        expect(state.repoDocument?.snapshotId, rows.first.snapshotId);
        expect(state.repoErrorMessage, isNull);
        expect(state.repoNoticeMessage, contains(install ? '已应用' : '已保存订阅'));
        expect(changes, 1);
        expect(state.repoCollection.repositories, hasLength(1));
        expect(state.repoInstallResult?.added, install ? 1 : null);
        await nextReview();
        if (scenario != _Case.management) return;

        final id = state.repoCollection.repositories.single.repositoryId;
        changes = 0;
        view().onResumeAllInstalled!();
        await t.pump();
        expect(state.repoNoticeMessage, contains('所有集合已恢复'));
        expect(changes, 0);
        if (!install) {
          state.repoSessions.clear();
          await state.checkSubscriptions();
          final session = state.repoSessions[id];
          expect(session, isNotNull);
          index.offline = true;
          await state.checkSubscriptions();
          index.offline = false;
          expect(state.repoSessions[id], same(session));
          final lateIndex = index.review = Completer<void>();
          index.reviewing = false;
          final refresh = state.checkSubscriptions();
          await until(() => index.reviewing);
          state.backgroundToken!.cancel();
          lateIndex.complete();
          await refresh;
          expect(state.repoSessions[id], same(session));
          expect(changes, 0);
        }
        expect(await snapshots(), hasLength(2));

        view().onToggleRepositoryEnabled!('missing', false);
        await t.pump();
        expect(view().model.actionErrorMessage, contains('仓库不存在'));
        expect(changes, 0);

        view().onToggleRepositoryEnabled!(id, false);
        await until(() => !state.repoCollection.repositories.single.enabled);
        expect(changes, 1);
        expect(await snapshots(), hasLength(3));
        changes = 0;
        expect(
          await t.runAsync(() => write('external')),
          StreamRuleSnapshotSaveOutcome.added,
        );
        view().onToggleRepositoryEnabled!(id, true);
        await until(() => state.repoErrorMessage != null);
        expect(state.repoErrorMessage, contains('冲突'));
        expect(await snapshots(), hasLength(4));
        expect(changes, 0);
      });
    }
  }
}
