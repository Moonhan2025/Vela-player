import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';

Widget _host(Widget body) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(
      const AppearancePreferences(reduceMotion: true),
    ),
    child: Scaffold(body: body),
  ),
);

Finder _key(String name) => find.byKey(ValueKey(name));

Future<void> _tap(WidgetTester tester, String name) async {
  final target = _key(name);
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

final _payload = jsonEncode({
  'name': 'Fixture',
  'version': '1',
  'api': '10',
  'type': 'anime',
  'baseURL': 'https://fixture.example.invalid/',
  'enabled': false,
  'muliSources': true,
  'useNativePlayer': true,
  'searchURL': 'https://fixture.example.invalid/find?q=@keyword',
  'searchList': '//article',
  'searchName': '//a',
  'searchResult': '//a',
  'chapterRoads': '//section',
  'chapterResult': '//a',
});

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('explicit return to episode uses the primary action pair $theme', (t) async {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
      );
      var continued = 0;
      var dismissed = 0;
      Future<void> show({bool canContinue = true, bool enabled = true}) async {
        await t.pumpWidget(MaterialApp(home: VelaAppearanceScope(
          tokens: tokens,
          child: Scaffold(body: StreamRepositoryView(
            model: StreamRepositoryViewModel(installResult: StreamRepositoryResult(
              title: '安装结果', message: '已保存', added: 1, canContinue: canContinue,
            )),
            onContinueResult: enabled ? () => continued++ : null,
            onDismissResult: () => dismissed++,
          )),
        )));
        await t.pumpAndSettle();
      }
      const key = 'repository-result-add-and-continue';
      final trigger = _key(key);
      await show(canContinue: false);
      expect(trigger, findsNothing);
      await show(enabled: false);
      expect(t.widget<FilledButton>(trigger).onPressed, isNull);
      await _tap(t, 'repository-result-done');
      expect(dismissed, 1);
      await show();
      expect(continued, 0);
      expect(trigger.hitTestable(), findsOneWidget);
      final style = t.widget<FilledButton>(trigger).style!;
      for (final state in <Set<WidgetState>>[
        {}, {WidgetState.hovered}, {WidgetState.pressed}, {WidgetState.focused},
      ]) {
        expect(style.backgroundColor!.resolve(state), tokens.actionAccentColor);
        expect(style.foregroundColor!.resolve(state), tokens.onActionAccentColor);
      }
      await _tap(t, key);
      expect(continued, 1);
      expect(dismissed, 1);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('four tasks wrap, retain the editor and reject a late picker', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final picked = Completer<List<String>?>();
    await t.pumpWidget(_host(StreamWorkspace(
      initialDestination: StreamWorkspaceDestination.rules,
      pickRuleJsonFiles: () => picked.future,
    )));
    await t.pumpAndSettle();
    final editor = t.state(_key('stream-workspace-rules'));
    await _tap(t, 'stream-rule-pick-json');
    for (final task in ['discover', 'installed', 'manage', 'local']) {
      final key = 'stream-sources-tab-$task';
      await _tap(t, key);
      final chip = t.widget<ChoiceChip>(_key(key));
      expect(chip.selected, isTrue);
      expect(chip.showCheckmark, isFalse);
      expect(chip.side, BorderSide.none);
      expect(_key('repository-tab-$task'), findsNothing);
      expect(t.takeException(), isNull);
    }
    expect(t.state(_key('stream-workspace-rules')), same(editor));
    picked.complete([_payload]);
    await t.pumpAndSettle();
    expect(_key('stream-rule-preview'), findsNothing);
    await _tap(t, 'stream-rule-pick-json');
    expect(_key('stream-rule-preview'), findsOneWidget);
    await _tap(t, 'stream-rule-cancel-preview');
    expect(_key('stream-rule-preview'), findsNothing);
  });

  testWidgets('keyboard review, cancellation and retry use the active owner', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final reviewed = <String>[];
    var cancels = 0;
    var retries = 0;
    Future<void> show({bool busy = false, bool failed = false}) async {
      await t.pumpWidget(_host(StreamRepositoryView(
        model: StreamRepositoryViewModel(
          initialTab: StreamRepositoryTab.manage,
          isLoading: busy,
          loadingStageLabel: 'Reading',
          sourceStateOverride: failed ? StreamRepositorySourceState.networkFailure : null,
          actionErrorMessage: failed ? 'Fixture timeout' : null,
        ),
        onReviewHttpsRepository: reviewed.add,
        onCancelLoading: () => cancels++,
        onRetryNetwork: () => retries++,
      )));
      await t.pumpAndSettle();
    }

    await show();
    final field = _key('repository-https-field');
    const address = 'https://example.invalid/index.json';
    await t.enterText(field, '  $address  ');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(reviewed, [address]);
    await show(busy: true);
    expect(t.widget<TextField>(field).enabled, isFalse);
    expect(t.widget<OutlinedButton>(_key('repository-https-review')).onPressed, isNull);
    await _tap(t, 'repository-cancel-loading');
    expect(cancels, 1);
    await show(failed: true);
    expect(find.text('Fixture timeout'), findsOneWidget);
    await _tap(t, 'repository-retry-network');
    expect(retries, 1);
    await show();
    expect(_key('repository-loading'), findsNothing);
    expect(t.widget<TextField>(field).controller!.text.trim(), address);
    expect(t.takeException(), isNull);
  });

  testWidgets('same display name cannot replace a different owner or its approval', (t) async {
    await t.binding.setSurfaceSize(const Size(1000, 950));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(_host(StreamRuleView(
      model: StreamRuleManagerViewModel(rules: const [
        StreamRuleEntryViewData(ruleId: 'local', name: 'Same'),
        StreamRuleEntryViewData(ruleId: 'other', name: 'Same', orderGroup: ('b', 'c')),
      ]),
      onDeleteRule: (_) => fail('no delete expected'),
    )));
    expect(_key('stream-rule-delete-local'), findsOneWidget);
    expect(_key('stream-rule-delete-other'), findsNothing);
    expect(find.textContaining('仓库 b · 集合 c'), findsOneWidget);

    Future<void> preview(String id) => t.pumpWidget(_host(StreamRepositoryView(
      model: StreamRepositoryViewModel(
        installPreview: StreamRepositoryPreview(entries: [
          StreamRepositoryPreviewEntry(
            kind: StreamRepositoryPreviewKind.updated,
            name: 'Same',
            version: '2',
            permissionExpansion: true,
            repositoryId: id,
            collectionId: 'c',
          ),
        ]),
      ),
      onConfirmInstallPreview: () => fail('no confirm expected'),
    )));
    bool allowed() => t.widget<FilledButton>(_key('repository-confirm-preview')).onPressed != null;
    await preview('a');
    expect(allowed(), isFalse);
    await _tap(t, 'repository-permission-ack');
    expect(allowed(), isTrue);
    await preview('b');
    expect(allowed(), isFalse);
  });

  testWidgets('paused collection only masks its own same-name installed item', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final entry = const StreamRepositoryIndexParser().parseJson(
      '[{"name":"fixture","version":"1","useNativePlayer":true,'
      '"antiCrawlerEnabled":false,"author":"fixture","lastUpdate":"2026-01-01"}]',
    ).entries.single;
    final changed = <String>[];
    await t.pumpWidget(_host(StreamRepositoryView(
      model: StreamRepositoryViewModel(
        initialTab: StreamRepositoryTab.installed,
        sourceStateOverride: StreamRepositorySourceState.ready,
        collections: [
          for (final repo in ['a', 'b'])
            StreamRepositoryCollectionViewData(
              repositoryId: repo,
              repositoryName: 'Same',
              collectionId: 'c',
              name: 'Collection',
              paused: repo == 'a',
              enabled: true,
              itemCount: 1,
            ),
        ],
        installed: [
          for (final repo in ['a', 'b'])
            StreamRepositorySourceViewData(
              repositoryId: repo,
              repositoryName: 'Same',
              collectionId: 'c',
              itemId: 'i',
              entry: entry,
            ),
        ],
      ),
      onToggleInstalledPaused: (ref, _) => changed.add(ref.key),
    )));
    expect(find.text('集合已暂停'), findsOneWidget);
    expect(t.widget<OutlinedButton>(_key('repository-installed-toggle-a::c::i')).onPressed, isNull);
    await _tap(t, 'repository-installed-toggle-b::c::i');
    expect(changed, ['b::c::i']);
    expect(t.takeException(), isNull);
  });

  group('isolated repository', () {
    late Directory root;
    late SqliteLibraryRepository db;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('vela-online-workspace-');
      db = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      );
    });
    tearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });

    testWidgets('save once, enable from local rules and reload installed without play', (t) async {
      await t.binding.setSurfaceSize(const Size(1080, 860));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final pending = Completer<String?>();
      var attempts = 0;
      var plays = 0;
      Future<void> settle() async {
        for (var i = 0; i < 40; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await t.pump(const Duration(milliseconds: 45));
        }
      }
      Future<void> tap(String name) async {
        await t.ensureVisible(_key(name));
        await t.pump();
        await t.tap(_key(name));
        await settle();
      }
      Future<int> count() async => (await t.runAsync(() async {
        final rows = await db.listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey);
        return rows.length;
      }))!;
      try {
        await t.pumpWidget(_host(StreamWorkspace(
          initialDestination: StreamWorkspaceDestination.rules,
          repositoryResolver: () async => db,
          pasteDirectRuleText: () async {
            attempts++;
            if (attempts == 1) return pending.future;
            if (attempts == 2) throw const FormatException('fixture');
            return _payload;
          },
          onPlayIntent: (_) async { plays++; },
        )));
        await settle();
        await tap('stream-sources-tab-manage');
        await tap('repository-direct-paste');
        expect(_key('repository-loading'), findsOneWidget);
        await tap('stream-sources-tab-installed');
        pending.complete(_payload);
        await settle();
        expect(_key('repository-direct-preview'), findsNothing);
        expect(_key('repository-loading'), findsNothing);
        await tap('stream-sources-tab-manage');
        await tap('repository-direct-paste');
        expect(find.text('读取播放来源失败，请重试。'), findsOneWidget);
        await tap('repository-direct-paste');
        expect(_key('repository-direct-preview'), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle();
        expect(_key('repository-direct-preview'), findsNothing);
        expect(await count(), 0);
        await tap('repository-direct-paste');
        expect(await count(), 0);
        await tap('repository-direct-confirm');
        expect(_key('repository-result-stage'), findsOneWidget);
        expect(_key('repository-result-add-and-continue'), findsNothing);
        expect(await count(), 1);
        await tap('repository-result-done');
        await tap('stream-sources-tab-local');
        final model = t.widget<StreamRuleView>(find.byType(StreamRuleView)).model;
        final rule = model.rules.single;
        expect(rule.enabled, isFalse);
        await tap('stream-rule-toggle-${rule.ruleId}');
        expect(await count(), 2);
        await tap('stream-sources-tab-installed');
        expect(find.text('Fixture'), findsOneWidget);
        expect(find.text('启用中'), findsOneWidget);
        // Drop both the widget cache and the SQLite connection on every reopen.
        for (var n = 1; n <= 2; n++) {
          await t.pumpWidget(const SizedBox.shrink());
          await settle();
          await t.runAsync(() async {
            await db.close();
            db = await SqliteLibraryRepository.open(
              VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
            );
          });
          await t.pumpWidget(_host(StreamWorkspace(
            initialDestination: StreamWorkspaceDestination.rules,
            repositoryResolver: () async => db,
            onPlayIntent: (_) async { plays++; },
          )));
          await settle();
          final restored = t.widget<StreamRuleView>(find.byType(StreamRuleView)).model.rules.single;
          expect(restored.ruleId, rule.ruleId);
          expect(restored.enabled, isTrue);
          await tap('stream-sources-tab-installed');
          expect(find.text('Fixture'), findsOneWidget);
          expect(find.text('启用中'), findsOneWidget);
          expect(await count(), 2);
          expect(plays, 0);
          debugPrint('Reopen $n: enabled in local and installed, 2 snapshots, 0 plays');
        }
        expect(plays, 0);
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        await settle();
        await t.runAsync(() => db.flush());
      }
    });
  });
}
