import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart'
    show currentRuleEditor;
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

const _address = 'https://example.invalid/rules/one.json';
const _file = 'direct-pick-file';
const _paste = 'direct-paste';
const _https = 'https-review';

String _rule(String name) => jsonEncode({
  'name': name,
  'version': '1',
  'api': '10',
  'type': 'anime',
  'baseURL': 'https://example.invalid/',
  'muliSources': true,
  'useNativePlayer': true,
  'author': 'fixture',
  'lastUpdate': '2026-01-01',
  'searchURL': 'https://example.invalid/find?q=@keyword',
  'searchList': '//article',
  'searchName': '//a',
  'searchResult': '//a',
  'chapterRoads': '//section',
  'chapterResult': '//a',
});

class _Transport implements StreamRepositoryFetcher {
  int calls = 0;
  bool redirect = false;
  bool offline = false;
  Completer<void>? barrier;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    calls++;
    if (offline) {
      return StreamRepositoryFetchResponse.failure('timeout', 'fixture');
    }
    await barrier?.future;
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: const {'content-type': 'application/json'},
      bodyBytes: utf8.encode(_rule('network')),
      uri: redirect ? Uri.parse('https://other.invalid/moved.json') : uri,
    );
  }
}

Finder _key(String suffix) => find.byKey(ValueKey('repository-$suffix'));

enum _Write { conflict, unavailable, dispose }

class _Page {
  _Page(this.tester);
  final WidgetTester tester;
  late SqliteLibraryRepository db;
  final transport = _Transport();
  int reads = 0;
  int picks = 0;
  int saves = 0;
  int plays = 0;
  Future<List<String>?> Function()? picker;
  Future<String?> Function()? paste;
  Future<SqliteLibraryRepository?> Function()? resolveWrite;
  Future<SqliteLibraryRepository?> Function()? readOverride;

  Future<void> start() async {
    late File file;
    final root = (await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('import-confirm-');
      file = await File('${root.path}/fixture.json')
          .writeAsString(_rule('local'));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
      db = await SqliteLibraryRepository.open(data);
      return root;
    }))!;
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      return {'text': _rule('clipboard')};
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/file_selector'),
      (call) async {
        picks++;
        return [file.path];
      },
    );
    await tester.binding.setSurfaceSize(const Size(1200, 1500));
    await show(true);
    expect((reads, picks, transport.calls), (0, 0, 0));
    expect(saves, 0);
  }

  Future<void> show(bool active) async {
    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(
            AppearancePreferences.defaults,
          ),
          child: Scaffold(
            body: TickerMode(
              enabled: active,
              child: StreamRepositoryBindingView(
                repositoryResolver: () async {
                  final write = resolveWrite;
                  if (write != null && currentRuleEditor?.base != null) {
                    return write();
                  }
                  return readOverride == null ? db : await readOverride!();
                },
                initialTab: StreamRepositoryTab.manage,
                pickDirectRuleFiles: picker,
                pasteDirectRuleText: paste,
                repositoryFetcher: transport,
                onSaved: () => saves++,
                onContinueOriginalIntent: () => plays++,
              ),
            ),
          ),
        ),
      ),
    );
    await settle();
  }

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 4)),
      );
    }
    await tester.pump();
    // End the UI's SQLite queue in real time, even if a later assertion fails.
    await snapshots();
  }

  Future<void> tap(String name) async {
    final target = _key(name);
    await tester.ensureVisible(target);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(target);
    await settle();
    if (name == 'direct-confirm') {
      expect(_key('result-stage'), findsOneWidget);
      await tap('result-done');
    }
  }

  Future<void> request(String action) async {
    if (action == _https) {
      await tester.enterText(_key('https-field'), _address);
      await tap(_https);
      await tap('network-confirm');
    } else {
      await tap(action);
    }
  }

  Future<List<String>> snapshots([SqliteLibraryRepository? target]) async {
    List<String>? snapshots;
    await tester.runAsync(() async {
      final query = (target ?? db).listStreamRuleSnapshots(kStreamSourceSnapshotScopeKey);
      unawaited(
        query.then((rows) {
          snapshots = rows.map((r) => r.rulesJson).toList();
        }),
      );
    });
    // A preceding widget write may still be completing in fake time.
    for (var i = 0; snapshots == null && i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 4)),
      );
    }
    expect(snapshots, isNotNull, reason: 'snapshot read did not complete');
    return snapshots!;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  EditableText.debugDeterministicCursor = true;

  for (final source in {
    _file: 'local',
    _paste: 'clipboard',
    _https: 'network',
  }.entries) {
    testWidgets(
      '${source.key} requests preview, cancel, save once, reject duplicate',
      (tester) async {
        final page = _Page(tester);
        await page.start();
        if (source.key == _https) {
          await tester.enterText(_key('https-field'), _address);
          await page.tap(_https);
          await page.tap('network-cancel');
          expect(page.transport.calls, 0);
        }
        await page.request(source.key);
        expect(_key('direct-preview'), findsOneWidget);
        expect(await page.snapshots(), isEmpty);
        await page.tap('direct-cancel');
        expect(await page.snapshots(), isEmpty);
        expect(page.saves, 0);
        await page.request(source.key);
        await page.tap('direct-confirm');
        expect(page.saves, 1);
        final saved = await page.snapshots();
        expect(saved, hasLength(1));
        final doc = StreamSourceSnapshotCodec.decode(saved.single);
        expect(doc.ruleBinding.rules.single.document.name, source.value);
        expect(doc.collection.repositories, isEmpty);
        expect((page.saves, page.plays), (1, 0));
        await page.request(source.key);
        expect(_key('direct-preview'), findsNothing);
        expect(find.textContaining('重复'), findsWidgets);
        expect(await page.snapshots(), saved);
        expect((page.saves, page.plays), (1, 0));
        expect(
          (page.picks, page.reads, page.transport.calls),
          switch (source.key) {
            _file => (3, 0, 0),
            _paste => (0, 3, 0),
            _ => (0, 0, 3),
          },
        );
      },
    );

    testWidgets('${source.key} ignores old response across retained A-B-A', (
      tester,
    ) async {
      final pending = Completer<void>();
      final page = _Page(tester)
        ..picker = () async {
          await pending.future;
          return [_rule('late')];
        }
        ..paste = () async {
          await pending.future;
          return _rule('late');
        };
      page.transport.barrier = pending;
      await page.start();
      await page.request(source.key);
      await page.show(false);
      await page.show(true);
      pending.complete();
      await page.settle();
      expect(page.saves, 0);
      expect(_key('direct-preview'), findsNothing);
      expect(await page.snapshots(), isEmpty);
      await page.tap(_paste);
      expect(_key('direct-preview'), findsOneWidget);
      await page.tap('direct-cancel');
      expect((page.saves, page.plays), (0, 0));
    });
  }

  for (final missing in [true, false]) {
    testWidgets('direct import cannot continue on ${missing ? "empty" : "stale"} readback', (tester) async {
      final page = _Page(tester);
      await page.start();
      final previous = Directory.systemTemp.createTempSync('vela-previous-');
      final other = (await tester.runAsync(() => SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': previous.path}),
      )))!;
      addTearDown(() async {
        await other.close();
        await previous.delete(recursive: true);
      });
      final binding = StreamSourceSnapshotBinding(repositoryResolver: () async => other);
      addTearDown(binding.cache.dispose);
      final preview = binding.previewFrom(null, StreamSourceSnapshotAggregate.empty().copyWith(
        workPreferences: {'prior': true},
      ));
      await tester.runAsync(() => binding.confirm(preview));
      await page.request(_paste);
      page.resolveWrite = () async {
        page.readOverride = () async => missing ? null : other;
        return page.db;
      };
      await tester.tap(_key('direct-confirm'));
      await page.settle();
      await page.snapshots(other);
      expect(await page.snapshots(), hasLength(1));
      expect((page.saves, page.plays), (0, 0));
      expect(find.textContaining('重新打开核对'), findsWidgets);
      expect(_key('result-stage'), findsNothing);
    });
  }

  for (final scenario in _Write.values) {
    testWidgets('direct write ${scenario.name} never reports a save', (
      tester,
    ) async {
      final release = Completer<SqliteLibraryRepository?>();
      var writes = 0;
      final page = _Page(tester)
        ..resolveWrite = () {
          writes++;
          return release.future;
        };
      await page.start();
      await page.request(_paste);
      await tester.tap(_key('direct-confirm'));
      await page.settle();
      expect(writes, 1);
      expect(page.saves, 0);
      expect(await page.snapshots(), isEmpty);

      if (scenario == _Write.conflict) {
        final external = StreamSourceSnapshotBinding(
          repositoryResolver: () async => page.db,
        );
        addTearDown(external.cache.dispose);
        final preview = external.previewFrom(
          null,
          StreamSourceSnapshotAggregate.empty().copyWith(
            workPreferences: {'external': true},
          ),
        );
        final result = await tester.runAsync(() => external.confirm(preview));
        expect(result?.outcome, StreamRuleSnapshotSaveOutcome.added);
      } else if (scenario == _Write.dispose) {
        await tester.pumpWidget(const SizedBox());
      }
      release.complete(scenario == _Write.unavailable ? null : page.db);
      await page.settle();
      final rows = await page.snapshots();
      expect(writes, 1);
      expect(page.saves, 0);
      expect(_key('result-stage'), findsNothing);
      expect(tester.takeException(), isNull);
      switch (scenario) {
        case _Write.conflict:
          expect(find.textContaining('其他操作更新'), findsWidgets);
          final winner = StreamSourceSnapshotCodec.decode(rows.single);
          expect(winner.workPreferences['external'], isTrue);
          expect(winner.ruleBinding.rules, isEmpty);
        case _Write.unavailable:
          expect(find.textContaining('存储暂不可用'), findsWidgets);
          expect(rows, isEmpty);
        case _Write.dispose:
          final saved = StreamSourceSnapshotCodec.decode(rows.single);
          expect(saved.ruleBinding.rules.single.document.name, 'clipboard');
      }
    });
  }

  testWidgets(
    'cancel, invalid, empty and oversized UTF-8 keep the installed snapshot',
    (tester) async {
      List<String>? payloads = [_rule('first')];
      final page = _Page(tester)..picker = () async => payloads;
      await page.start();
      await page.tap(_file);
      await page.tap('direct-confirm');
      final saved = await page.snapshots();
      expect(saved, hasLength(1));
      for (final input in <List<String>?>[
        null,
        [],
        ['   '],
        ['{broken'],
        [_rule('second').replaceFirst('fixture', '源' * 90000)],
        [for (var i = 0; i < 5; i++) _rule('file$i').padRight(220000)],
      ]) {
        payloads = input;
        await page.tap(_file);
        expect(_key('direct-preview'), findsNothing);
        expect(await page.snapshots(), saved);
        if (input != null && input.isNotEmpty) {
          expect(find.textContaining(RegExp('无效|为空|超出')), findsWidgets);
          if (input.first.length > 80000) {
            expect(find.textContaining('超出'), findsWidgets);
          }
        }
      }
      expect(page.saves, 1);
    },
  );

  testWidgets(
    'two taps share one operation, cancel permits retry and discards late read error',
    (tester) async {
      final pending = Completer<String?>();
      var calls = 0;
      final page = _Page(tester)
        ..paste = () =>
            ++calls == 1 ? pending.future : Future.value(_rule('next'));
      await page.start();
      await tester.tap(_key(_paste));
      await tester.tap(_key(_paste));
      await page.settle();
      expect(calls, 1);
      await page.tap('cancel-loading');
      expect(page.saves, 0);
      await page.tap(_paste);
      pending.completeError(StateError('private-fixture'));
      await page.settle();
      expect(find.textContaining('private-fixture'), findsNothing);
      expect(_key('direct-preview'), findsOneWidget);
      expect(page.saves, 0);
      await page.tap('direct-confirm');
      expect((page.saves, page.plays), (1, 0));
      expect(await page.snapshots(), hasLength(1));
    },
  );

  testWidgets(
    'refuse non-HTTPS and redirect, retry network failure without changing valid rules',
    (tester) async {
      final page = _Page(tester)..paste = () async => _rule('first');
      await page.start();
      await page.tap(_paste);
      await page.tap('direct-confirm');
      final saved = await page.snapshots();
      expect(saved, hasLength(1));
      await tester.enterText(
        _key('https-field'),
        'http://example.invalid/a.json',
      );
      await page.tap(_https);
      expect(page.transport.calls, 0);
      page.transport.redirect = true;
      await page.request(_https);
      expect(find.textContaining('同域同目录限制'), findsOneWidget);
      expect(_key('direct-preview'), findsNothing);
      page.transport.redirect = false;
      page.transport.offline = true;
      await page.request(_https);
      expect(await page.snapshots(), saved);
      page.transport.offline = false;
      await page.tap('retry-network');
      expect(_key('direct-preview'), findsOneWidget);
      expect(await page.snapshots(), saved);
      await page.tap('direct-cancel');
      expect((page.saves, page.plays, page.transport.calls), (1, 0, 3));
    },
  );
}
