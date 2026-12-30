import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/binding_state.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/view.dart';

final class _Fetcher implements StreamRepositoryFetcher {
  int requests = 0;
  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    requests++;
    return StreamRepositoryFetchResponse.failure(
      'unreachable',
      'offline fixture',
    );
  }
}

void main() {
  group('rule sliver viewport mounting', () {
    for (final preview in [true, false]) {
      testWidgets(
        'only viewport rows mounted, final row reachable (preview $preview)',
        (t) async {
          await t.pumpWidget(
            MaterialApp(
              home: VelaAppearanceScope(
                tokens: VelaVisualTokens.fromPreferences(
                  AppearancePreferences.defaults,
                ),
                child: Scaffold(
                  body: StreamRuleView(
                    model: StreamRuleManagerViewModel(
                      preview: preview
                          ? StreamRuleImportPreview(
                              entries: List.generate(
                                100,
                                (i) => StreamRuleImportPreviewEntry(
                                  disposition: StreamRuleImportDisposition.added,
                                  name: 'Rule $i',
                                ),
                              ),
                            )
                          : null,
                      rules: preview
                          ? []
                          : List.generate(
                              100,
                              (i) => StreamRuleEntryViewData(
                                ruleId: 'r$i',
                                name: 'Rule $i',
                              ),
                            ),
                    ),
                  ),
                ),
              ),
            ),
          );
          final key = ValueKey(
            preview ? 'stream-rule-preview-entry-99' : 'stream-rule-row-r99',
          );
          expect(find.byKey(key, skipOffstage: false), findsNothing);
          final last = find.byKey(key);
          expect(last, findsNothing);
          await t.scrollUntilVisible(
            last,
            600,
            scrollable: find.byType(Scrollable).first,
            maxScrolls: 100,
          );
          expect(last, findsOneWidget);
        },
      );
    }
  });

  group('sources tab lifecycle', () {
    testWidgets('lazy repository and retained local editor across all tabs', (
      t,
    ) async {
      await t.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final fetcher = _Fetcher();
      await t.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: StreamWorkspace(
                repositoryFetcher: fetcher,
                initialDestination: StreamWorkspaceDestination.rules,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final repo = find.byKey(
        const ValueKey('stream-workspace-repository'),
        skipOffstage: false,
      );
      final local = find.byKey(
        const ValueKey('stream-workspace-rules'),
        skipOffstage: false,
      );
      expect(repo, findsNothing);
      final editor = t.state(local);
      Future<void> select(String tab) async {
        await t.tap(find.byKey(ValueKey('stream-sources-tab-$tab')));
        await t.pumpAndSettle();
      }

      await select('discover');
      final state = t.state<RepositoryBindingState>(repo);
      await select('local');
      expect(t.state(local), same(editor));
      await select('discover');
      expect(t.state(repo), same(state));
      // A committed repository revision invalidates the local projection once.
      const url = 'https://repo-a.example.invalid/rules/';
      final committed = StreamSourceSnapshotDocument(
        snapshotId: 'fixture',
        ruleVersion: 'v1',
        createdAt: DateTime.utc(2026),
        aggregate: StreamSourceSnapshotAggregate.empty().copyWith(
          workPreferences: const {'subscription.demo': url},
          collection: StreamSourceCollectionSnapshot(
            repositories: [
              StreamSourceRepository(
                repositoryId: 'demo',
                upstreamId: url,
                name: 'Demo',
                kind: StreamSourceRepositoryKind.k1Index,
                enabled: true,
                updatesStopped: false,
                detached: false,
              ),
            ],
          ),
        ),
      );
      state.applyCommittedRepoDocument(committed);
      expect(TickerMode.valuesOf(t.element(local)).enabled, isFalse);
      await select('local');
      final refreshed = t.state(local);
      expect(refreshed, isNot(same(editor)));
      await select('discover');
      for (final tab in [
        'installed',
        'manage',
        'local',
        'discover',
        'local',
        'discover',
      ]) {
        await select(tab);
        expect(t.state(repo), same(state));
        expect(t.state(local), same(refreshed));
        expect(TickerMode.valuesOf(t.element(repo)).enabled, tab != 'local');
        if (tab == 'local') {
          await t.pump(const Duration(seconds: 16));
          expect(fetcher.requests, 0);
        }
      }
      await t.pump(const Duration(seconds: 6));
      expect(fetcher.requests, 1);
      await t.pump(const Duration(seconds: 12));
      expect(fetcher.requests, 1);
    });
    test('home_landing_slot', () {
      final source = File('lib/src/ui/home_landing_slot.dart').readAsStringSync();
      expect(source, contains('ExcludeFocus'));
      expect(source, contains('Offstage'));
    });
    test('workspace/stream_workspace/view', () {
      final source = File('lib/src/ui/workspace/stream_workspace/view.dart')
          .readAsStringSync();
      expect(source, contains('ExcludeFocus'));
      expect(source, contains('Offstage'));
    });
    test('workspace/stream_repository/binding_state', () {
      final source = File(
        'lib/src/ui/workspace/stream_repository/binding_state.dart',
      ).readAsStringSync();
      expect(source, contains('TickerMode'));
      expect(source, contains('maxConcurrency: 4'));
    });
  });
}
