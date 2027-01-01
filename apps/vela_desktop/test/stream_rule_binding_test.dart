import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_view.dart';

const _alphaBaseUrl = 'https://alpha.example.test';
const _betaBaseUrl = 'https://beta.example.test';

Map<String, Object?> _rule({
  String? id,
  String name = 'Alpha Rule',
  String baseUrl = _alphaBaseUrl,
  bool enabled = true,
  bool webview = false,
}) =>
    <String, Object?>{
      'id': ?id,
      'name': name,
      'baseUrl': baseUrl,
      'description': 'local fixture',
      'enabled': enabled,
      if (webview) 'useWebview': true,
      'search': <String, Object?>{
        'url': '$baseUrl/search?q={keyword}',
        'list': "//li[@class='hit']",
        'name': ".//span[@class='name']/text()",
        'result': ".//a/@href",
      },
      'detail': <String, Object?>{
        'url': '$baseUrl/detail{detailPath}',
        'name': "//h1/text()",
      },
      'chapter': <String, Object?>{
        'url': '$baseUrl/chapters{detailPath}',
        'list': "//ul[@id='chapters']/li",
        'name': ".//a/text()",
        'result': ".//a/@href",
      },
      'play': <String, Object?>{
        'url': '$baseUrl/play{chapterPath}',
        'list': '//source',
        'name': './@label',
        'result': './@src',
      },
    };

Map<String, Object?> _unsupportedRule() => <String, Object?>{
      'name': 'Unsupported Rule',
      'baseUrl': 'https://gamma.example.test',
      'search': <String, Object?>{
        'url': 'https://gamma.example.test/api',
        'responseType': 'graphql',
        'list': 'data.items',
        'fields': <String, Object?>{'name': 'name', 'url': 'url'},
      },
    };

String _json(Object? value) => jsonEncode(value);

class _TestIo {
  String? stored;
  int writes = 0;
  bool failNext = false;
  bool throwNext = false;

  Future<String?> read() async => stored;

  Future<bool> write(String value) async {
    writes += 1;
    if (throwNext) {
      throwNext = false;
      throw StateError('fixture write failure');
    }
    if (failNext) {
      failNext = false;
      return false;
    }
    stored = value;
    return true;
  }
}

String _enabledSignature(List<StreamRuleEnabledSource> sources) =>
    sources.map((source) => '${source.ruleId}@${source.version}').join(',');

StreamRuleBindingController _controller(
  _TestIo io, {
  List<String>? enabledNotifications,
  List<bool>? importResults,
  DateTime Function()? clock,
}) =>
    StreamRuleBindingController(
      readSnapshot: io.read,
      writeSnapshot: io.write,
      clock: clock,
      onEnabledSourcesChanged: enabledNotifications == null
          ? null
          : (sources) => enabledNotifications.add(_enabledSignature(sources)),
      onImportResult: importResults?.add,
    );

Future<void> _addRule(
  StreamRuleBindingController controller,
  Map<String, Object?> rule, {
  bool conflictUpdateConfirmed = false,
}) async {
  controller.previewImport(<String>[_json(rule)]);
  final saved = await controller.confirmImport(
    conflictUpdateConfirmed: conflictUpdateConfirmed,
  );
  expect(saved, isTrue);
}

void main() {
  group('StreamRuleBindingController snapshot and persistence', () {
    test(
      'negative: preview never persists, confirm saves only valid rule template once and duplicate re-import is safe',
      () async {
        final io = _TestIo();
        final notifications = <String>[];
        final results = <bool>[];
        final controller = _controller(
          io,
          enabledNotifications: notifications,
          importResults: results,
        );

        await controller.initialize();
        expect(controller.viewModel.autoSelectSource, isTrue);
        expect(notifications, isEmpty);
        expect(results, isEmpty);

        controller.previewImport(<String>[
          _json(_rule(name: 'Alpha', enabled: true)),
          '{broken',
          _json(_unsupportedRule()),
        ]);

        expect(io.writes, 0);
        expect(controller.snapshot.rules, isEmpty);
        expect(controller.viewModel.rules, isEmpty);
        expect(controller.viewModel.preview, isNotNull);
        expect(
          controller.viewModel.preview!.countOf(
            StreamRuleImportDisposition.added,
          ),
          1,
        );
        expect(
          controller.viewModel.preview!.countOf(
            StreamRuleImportDisposition.invalid,
          ),
          1,
        );
        expect(
          controller.viewModel.preview!.countOf(
            StreamRuleImportDisposition.unsupported,
          ),
          1,
        );
        expect(controller.pendingConflictCount, 0);
        expect(notifications, isEmpty);
        expect(results, isEmpty);

        final saved = await controller.confirmImport();
        expect(saved, isTrue);
        expect(io.writes, 1);
        expect(controller.viewModel.preview, isNull);
        expect(controller.snapshot.rules, hasLength(1));
        final stored = controller.snapshot.rules.single;
        expect(stored.enabled, isTrue);
        expect(stored.document.name, 'Alpha');
        expect(stored.compiled.playReady, isTrue);
        expect(stored.history, isEmpty);
        expect(stored.document.version, isNotEmpty);
        expect(notifications, hasLength(1));
        expect(
          notifications.single,
          '${stored.document.id}@${stored.document.version}',
        );
        expect(results, <bool>[true]);

        final decoded = jsonDecode(io.stored!) as Map<String, Object?>;
        expect(decoded['schema'], 'vela.stream_rule_binding.v1');
        expect(decoded['autoSelectSource'], isTrue);
        final rulesJson = decoded['rules'] as List<Object?>;
        expect(rulesJson, hasLength(1));
        final documentJson =
            (rulesJson.single as Map<String, Object?>)['document']
                as Map<String, Object?>;
        expect(documentJson['version'], stored.document.version);
        final rulePayload = documentJson['rule'] as Map<String, Object?>;
        expect(rulePayload.containsKey('search'), isTrue);
        expect(rulePayload.containsKey('play'), isTrue);

        final staticSnapshot = await StreamRuleBindingView.load(
          readSnapshot: io.read,
        );
        expect(staticSnapshot.rules.single.document.id, stored.document.id);
        final enabledSources = await StreamRuleBindingView.loadEnabledSources(
          readSnapshot: io.read,
        );
        expect(enabledSources.single.version, stored.document.version);

        controller.previewImport(<String>[
          _json(_rule(name: 'Alpha', enabled: true)),
        ]);
        expect(
          controller.viewModel.preview!.countOf(
            StreamRuleImportDisposition.duplicate,
          ),
          1,
        );
        expect(controller.viewModel.preview!.hasActionableEntries, isFalse);
        expect(await controller.confirmImport(), isFalse);
        expect(io.writes, 1);
        expect(controller.snapshot.rules, hasLength(1));
        expect(notifications, hasLength(1));
        controller.dispose();
      },
    );

    test(
      'negative: conflict update needs second confirmation, keeps enabled state, persists history and rolls back after restart',
      () async {
        final io = _TestIo();
        final notifications = <String>[];
        final results = <bool>[];
        final controller = _controller(
          io,
          enabledNotifications: notifications,
          importResults: results,
        );
        await controller.initialize();
        await _addRule(
          controller,
          _rule(id: 'alpha-rule', name: 'Alpha', enabled: true),
        );
        final v1 = controller.snapshot.rules.single;
        notifications.clear();
        results.clear();

        controller.previewImport(<String>[
          _json(_rule(id: 'alpha-rule', name: 'Alpha Updated', enabled: false)),
        ]);
        expect(controller.viewModel.preview!.countOf(
          StreamRuleImportDisposition.conflict,
        ), 1);
        expect(controller.pendingConflictCount, 1);
        final writesBefore = io.writes;

        expect(await controller.confirmImport(), isFalse);
        expect(io.writes, writesBefore);
        expect(controller.snapshot.rules.single.document.version, v1.document.version);
        expect(controller.snapshot.rules.single.document.name, 'Alpha');
        expect(notifications, isEmpty);
        expect(results, isEmpty);

        expect(
          await controller.confirmImport(conflictUpdateConfirmed: true),
          isTrue,
        );
        expect(io.writes, writesBefore + 1);
        final v2 = controller.snapshot.rules.single;
        expect(v2.document.id, v1.document.id);
        expect(v2.document.version, isNot(v1.document.version));
        expect(v2.document.name, 'Alpha Updated');
        expect(v2.enabled, isTrue);
        expect(v2.history, hasLength(1));
        expect(v2.history.single.document.version, v1.document.version);
        expect(v2.history.single.enabled, isTrue);
        expect(notifications, hasLength(1));
        expect(notifications.single, '${v2.document.id}@${v2.document.version}');
        expect(results, <bool>[true]);

        final restartedNotifications = <String>[];
        final restarted = _controller(
          io,
          enabledNotifications: restartedNotifications,
        );
        await restarted.initialize();
        expect(restartedNotifications, isEmpty);
        expect(restarted.snapshot.autoSelectSource, isTrue);
        expect(restarted.snapshot.rules.single.document.version, v2.document.version);
        expect(restarted.snapshot.rules.single.enabled, isTrue);
        expect(restarted.snapshot.rules.single.history, hasLength(1));
        expect(restarted.viewModel.rules.single.canRollback, isTrue);

        io.failNext = true;
        expect(await restarted.rollbackRule(v1.document.id), isFalse);
        expect(restarted.snapshot.rules.single.document.version, v2.document.version);
        expect(restarted.snapshot.rules.single.history, hasLength(1));
        expect(restartedNotifications, isEmpty);

        expect(await restarted.rollbackRule(v1.document.id), isTrue);
        final rolledBack = restarted.snapshot.rules.single;
        expect(rolledBack.document.version, v1.document.version);
        expect(rolledBack.document.name, 'Alpha');
        expect(rolledBack.enabled, isTrue);
        expect(rolledBack.history, isEmpty);
        expect(restartedNotifications, hasLength(1));
        expect(
          restartedNotifications.single,
          '${v1.document.id}@${v1.document.version}',
        );

        final restartedAgain = _controller(io);
        await restartedAgain.initialize();
        expect(restartedAgain.snapshot.rules.single.document.version, v1.document.version);
        expect(restartedAgain.snapshot.rules.single.history, isEmpty);
        controller.dispose();
        restarted.dispose();
        restartedAgain.dispose();
      },
    );

    test(
      'negative: cancel and failed writes keep old config, callbacks fire only on save success, enable sort delete and auto select persist',
      () async {
        final io = _TestIo();
        final notifications = <String>[];
        final results = <bool>[];
        final controller = _controller(
          io,
          enabledNotifications: notifications,
          importResults: results,
        );
        await controller.initialize();
        await _addRule(controller, _rule(name: 'Alpha', enabled: true));
        final alpha = controller.snapshot.rules.single;
        notifications.clear();
        results.clear();
        final writesAfterSetup = io.writes;

        controller.previewImport(<String>[
          _json(_rule(name: 'Beta', baseUrl: _betaBaseUrl, enabled: true)),
        ]);
        expect(controller.cancelPreview(), isTrue);
        expect(controller.viewModel.preview, isNull);
        expect(io.writes, writesAfterSetup);
        expect(await controller.confirmImport(), isFalse);
        expect(io.writes, writesAfterSetup);
        expect(notifications, isEmpty);
        expect(results, isEmpty);

        controller.previewImport(<String>[
          _json(_rule(name: 'Beta', baseUrl: _betaBaseUrl, enabled: true)),
        ]);
        io.failNext = true;
        expect(await controller.confirmImport(), isFalse);
        expect(io.writes, writesAfterSetup + 1);
        expect(controller.snapshot.rules, hasLength(1));
        expect(controller.snapshot.rules.single.document.id, alpha.document.id);
        expect(controller.errorMessage, contains('保留原配置'));
        expect(notifications, isEmpty);
        expect(results, isEmpty);

        expect(await controller.confirmImport(), isTrue);
        expect(io.writes, writesAfterSetup + 2);
        expect(controller.snapshot.rules, hasLength(2));
        expect(notifications, hasLength(1));
        expect(results, <bool>[true]);
        final beta = controller.snapshot.rules.firstWhere(
          (rule) => rule.document.name == 'Beta',
        );

        io.throwNext = true;
        expect(await controller.setRuleEnabled(alpha.document.id, false), isFalse);
        expect(controller.snapshot.rules.first.enabled, isTrue);
        expect(notifications, hasLength(1));

        expect(await controller.setRuleEnabled(alpha.document.id, false), isTrue);
        expect(controller.snapshot.rules.first.enabled, isFalse);
        expect(notifications, hasLength(2));
        expect(notifications.last, '${beta.document.id}@${beta.document.version}');

        expect(await controller.setAutoSelectSource(false), isTrue);
        expect(controller.snapshot.autoSelectSource, isFalse);
        expect(notifications, hasLength(2));

        expect(await controller.moveRule(1, 0), isTrue);
        expect(
          controller.snapshot.rules.map((rule) => rule.document.name),
          <String>['Beta', 'Alpha'],
        );

        io.failNext = true;
        expect(await controller.deleteRule(beta.document.id), isFalse);
        expect(controller.snapshot.rules, hasLength(2));
        expect(await controller.deleteRule(beta.document.id), isTrue);
        expect(controller.snapshot.rules, hasLength(1));
        expect(
          controller.snapshot.rules.single.document.id,
          alpha.document.id,
        );
        expect(notifications.last, '');

        final restarted = _controller(io);
        await restarted.initialize();
        expect(restarted.snapshot.autoSelectSource, isFalse);
        expect(restarted.snapshot.rules, hasLength(1));
        expect(restarted.snapshot.rules.single.enabled, isFalse);
        expect(restarted.snapshot.rules.single.document.id, alpha.document.id);
        controller.dispose();
        restarted.dispose();
      },
    );

    test(
      'negative: recent playback pure function requires exact rule version and safe output, stores no transient link',
      () async {
        final io = _TestIo();
        final notifications = <String>[];
        final results = <bool>[];
        var now = DateTime.utc(2026, 12, 17, 8, 30);
        final controller = _controller(
          io,
          enabledNotifications: notifications,
          importResults: results,
          clock: () => now,
        );
        await controller.initialize();
        await _addRule(
          controller,
          _rule(id: 'alpha-rule', name: 'Alpha', enabled: true),
        );
        notifications.clear();
        results.clear();

        final current = controller.snapshot.rules.single;
        final document = current.document;
        final safeOutput = Uri.parse(
          'https://cdn.example.test/media/stream-1.m3u8',
        );
        final playedAt = DateTime.utc(2026, 12, 17, 9, 0);

        expect(
          identical(
            recordVerifiedStreamRulePlayback(
              controller.snapshot,
              ruleId: document.id,
              ruleVersion: 'stale-version',
              outputUri: safeOutput,
              playedAt: playedAt,
            ),
            controller.snapshot,
          ),
          isTrue,
        );
        expect(
          identical(
            recordVerifiedStreamRulePlayback(
              controller.snapshot,
              ruleId: document.id,
              ruleVersion: document.version,
              outputUri: Uri.parse('http://127.0.0.1/internal.m3u8'),
              playedAt: playedAt,
            ),
            controller.snapshot,
          ),
          isTrue,
        );
        expect(
          identical(
            recordVerifiedStreamRulePlayback(
              controller.snapshot,
              ruleId: document.id,
              ruleVersion: document.version,
              outputUri: Uri.parse(
                'https://cdn.example.test/play?token=secret-value',
              ),
              playedAt: playedAt,
            ),
            controller.snapshot,
          ),
          isTrue,
        );
        expect(
          identical(
            recordVerifiedStreamRulePlayback(
              controller.snapshot,
              ruleId: 'missing-rule',
              ruleVersion: document.version,
              outputUri: safeOutput,
              playedAt: playedAt,
            ),
            controller.snapshot,
          ),
          isTrue,
        );

        final pureUpdated = recordVerifiedStreamRulePlayback(
          controller.snapshot,
          ruleId: document.id,
          ruleVersion: document.version,
          outputUri: safeOutput,
          playedAt: playedAt,
        );
        expect(identical(pureUpdated, controller.snapshot), isFalse);
        expect(pureUpdated.recentFor(document), playedAt);
        expect(pureUpdated.toJsonString().contains('cdn.example.test'), isFalse);

        now = playedAt;
        final writesBefore = io.writes;
        expect(
          await controller.recordPlaybackOutput(
            ruleId: document.id,
            ruleVersion: document.version,
            outputUri: safeOutput,
          ),
          isTrue,
        );
        expect(io.writes, writesBefore + 1);
        expect(controller.snapshot.recentFor(document), playedAt);
        expect(controller.viewModel.rules.single.lastPlayedAt, playedAt);
        expect(io.stored!.contains('cdn.example.test'), isFalse);
        expect(io.stored!.contains('secret-value'), isFalse);

        final restarted = _controller(io);
        await restarted.initialize();
        expect(restarted.snapshot.recentFor(document), playedAt);
        expect(restarted.viewModel.rules.single.lastPlayedAt, playedAt);
        final writesBeforeStale = io.writes;
        expect(
          await restarted.recordPlaybackOutput(
            ruleId: document.id,
            ruleVersion: 'stale-version',
            outputUri: safeOutput,
          ),
          isFalse,
        );
        expect(io.writes, writesBeforeStale);

        restarted.previewImport(<String>[
          _json(_rule(id: 'alpha-rule', name: 'Alpha v2', enabled: true)),
        ]);
        expect(
          await restarted.confirmImport(conflictUpdateConfirmed: true),
          isTrue,
        );
        final updated = restarted.snapshot.rules.single;
        expect(updated.document.version, isNot(document.version));
        expect(restarted.viewModel.rules.single.lastPlayedAt, isNull);

        expect(
          await restarted.setRuleEnabled(updated.document.id, false),
          isTrue,
        );
        final writesBeforeDisabled = io.writes;
        expect(
          await restarted.recordPlaybackOutput(
            ruleId: updated.document.id,
            ruleVersion: updated.document.version,
            outputUri: safeOutput,
          ),
          isFalse,
        );
        expect(io.writes, writesBeforeDisabled);

        final malicious = jsonEncode(<String, Object?>{
          'schema': 'vela.stream_rule_binding.v1',
          'rules': <Object?>[
            <String, Object?>{
              'enabled': true,
              'document': <String, Object?>{
                'schema': 'vela.stream_rule.v1',
                'id': 'bad',
                'version': 'v1',
                'name': 'Bad Secret Rule',
                'enabled': true,
                'rule': <String, Object?>{
                  ..._rule(name: 'Bad Secret Rule'),
                  'search': <String, Object?>{
                    'url': '$_alphaBaseUrl/search?q={keyword}',
                    'list': "//li[@class='hit']",
                    'name': ".//span/text()",
                    'result': ".//a/@href",
                    'headers': <String, Object?>{
                      'Authorization': 'Bearer fixture-secret-token-12345',
                    },
                  },
                },
              },
            },
          ],
        });
        final parsed = StreamRuleBindingSnapshot.parseSnapshot(malicious);
        expect(parsed.rules, isEmpty);
        expect(parsed.autoSelectSource, isTrue);
        controller.dispose();
        restarted.dispose();
      },
    );
  });

  group('StreamRuleBindingView composition', () {
    testWidgets('local top and bottom persist once per click at narrow width', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final io = _TestIo();
      final setup = _controller(io);
      await setup.initialize();
      for (final name in ['alpha', 'beta', 'gamma']) {
        await _addRule(
          setup,
          _rule(id: '$name-rule', name: name, enabled: true),
        );
      }
      setup.dispose();
      final before = io.writes;
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: StreamRuleBindingView(
                readSnapshot: io.read,
                writeSnapshot: io.write,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder button(String op, String name) =>
          find.byKey(ValueKey('stream-rule-move-$op-$name-rule'));
      expect(
        tester.widget<OutlinedButton>(button('top', 'alpha')).onPressed,
        isNull,
      );
      expect(
        tester.widget<OutlinedButton>(button('bottom', 'gamma')).onPressed,
        isNull,
      );
      for (final (op, name) in [('top', 'gamma'), ('bottom', 'alpha')]) {
        final target = button(op, name);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      expect(io.writes, before + 2);
      final restarted = _controller(io);
      await restarted.initialize();
      expect(restarted.snapshot.rules.map((r) => r.document.name), [
        'gamma',
        'beta',
        'alpha',
      ]);
      restarted.dispose();
    });

    testWidgets(
      'mounts U1 view with file picker callback and notifies/returns true only after persistence succeeds',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final io = _TestIo();
        final notifications = <String>[];
        final results = <bool>[];

        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: StreamRuleBindingView(
                  readSnapshot: io.read,
                  writeSnapshot: io.write,
                  onEnabledSourcesChanged: (sources) =>
                      notifications.add(_enabledSignature(sources)),
                  onImportResult: results.add,
                  onPickJsonFiles: () async => <String>[
                    _json(_rule(name: 'Alpha', enabled: true)),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(StreamRuleView), findsOneWidget);
        final autoSwitch = tester.widget<Switch>(
          find.byKey(const ValueKey<String>('stream-rule-auto-source')),
        );
        expect(autoSwitch.value, isTrue);
        expect(io.writes, 0);
        expect(notifications, isEmpty);
        expect(results, isEmpty);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('stream-rule-pick-json')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('stream-rule-pick-json')),
        );
        await tester.pumpAndSettle();
        expect(io.writes, 0);
        expect(notifications, isEmpty);
        expect(results, isEmpty);
        expect(find.text('新增 1'), findsOneWidget);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        await tester.pumpAndSettle();
        expect(io.writes, 1);
        expect(notifications, hasLength(1));
        expect(results, <bool>[true]);
        expect(find.text('Alpha'), findsOneWidget);
      },
    );

    testWidgets(
      'conflict preview requires second confirmation dialog before writing and keeps old config when cancelled',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final io = _TestIo();
        final setup = _controller(io);
        await setup.initialize();
        await _addRule(
          setup,
          _rule(id: 'alpha-rule', name: 'Alpha', enabled: true),
        );
        setup.dispose();

        final notifications = <String>[];
        final results = <bool>[];
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: StreamRuleBindingView(
                  readSnapshot: io.read,
                  writeSnapshot: io.write,
                  onEnabledSourcesChanged: (sources) =>
                      notifications.add(_enabledSignature(sources)),
                  onImportResult: results.add,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(io.writes, 1);

        await tester.enterText(
          find.byKey(const ValueKey<String>('stream-rule-paste-field')),
          _json(_rule(id: 'alpha-rule', name: 'Alpha Updated', enabled: true)),
        );
        await tester.pump();
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('stream-rule-preview-paste')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('stream-rule-preview-paste')),
        );
        await tester.pumpAndSettle();
        expect(find.text('冲突 1'), findsOneWidget);
        expect(io.writes, 1);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(
            const ValueKey<String>('stream-rule-confirm-conflict-update'),
          ),
          findsOneWidget,
        );
        expect(io.writes, 1);
        expect(results, isEmpty);
        expect(notifications, isEmpty);

        await tester.tap(
          find.byKey(
            const ValueKey<String>('stream-rule-cancel-conflict-update'),
          ),
        );
        await tester.pumpAndSettle();
        expect(io.writes, 1);
        expect(results, isEmpty);
        expect(notifications, isEmpty);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(
            const ValueKey<String>('stream-rule-confirm-conflict-update'),
          ),
        );
        await tester.pumpAndSettle();
        expect(io.writes, 2);
        expect(results, <bool>[true]);
        expect(notifications, hasLength(1));
        expect(find.text('Alpha Updated'), findsOneWidget);
      },
    );
  });

  test(
    'verified WebView-only rule records recent playback',
    () async {
      final io = _TestIo();
      final controller = _controller(io);
      await controller.initialize();
      await _addRule(controller, _rule(name: 'WebView Rule', webview: true));
      final rule = controller.snapshot.rules.single;
      expect(rule.compiled.compatible, isTrue);
      expect(rule.compiled.requiresWebview, isTrue);
      expect(rule.compiled.playReady, isFalse);
      final playedAt = DateTime.utc(2026, 12, 17, 9);
      final outputUri = Uri.parse(
        'https://cdn.example.test/media/stream-1.m3u8',
      );
      final updated = recordVerifiedStreamRulePlayback(
        controller.snapshot,
        ruleId: rule.document.id,
        ruleVersion: rule.document.version,
        outputUri: outputUri,
        playedAt: playedAt,
      );
      expect(identical(updated, controller.snapshot), isFalse);
      expect(updated.recentFor(rule.document), playedAt);
      expect(
        await controller.recordPlaybackOutput(
          ruleId: rule.document.id,
          ruleVersion: rule.document.version,
          outputUri: outputUri,
        ),
        isTrue,
      );
      expect(controller.snapshot.recentFor(rule.document), isNotNull);
      controller.dispose();
    },
  );
}
