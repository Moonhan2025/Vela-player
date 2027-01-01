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
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/diagnostics_pane.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/install_preview.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

final class _ScriptedFetcher implements StreamRepositoryFetcher {
  _ScriptedFetcher(this._handler);

  final Future<StreamRepositoryFetchResponse> Function(Uri uri) _handler;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) => _handler(uri);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    await tester.pump(const Duration(milliseconds: 25));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 4)),
    );
  }
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DiagnosticsPane WebView2 status and guided install', () {
    testWidgets('shows installed version and copies redacted WebView2 line', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiagnosticsPane(
              controller: controller,
              enhancementStatus: status,
              snapshotLoader: () async => const StartupEnvironmentSnapshot(
                status: StartupStatus.ready,
              ),
              webViewRuntimeProbe: () async => (
                installed: true,
                version: '131.0.2903.86',
                label: '已安装 131.0.2903.86',
                diagnosticsLine:
                    'WebView2 Runtime = installed (131.0.2903.86) [filesystem]',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('WebView2 运行时'), findsOneWidget);
      expect(find.text('已安装 131.0.2903.86'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('diagnostics-install-webview2')),
        findsNothing,
      );

      final copy = find.byKey(const ValueKey<String>('diagnostics-copy-summary'));
      await tester.ensureVisible(copy);
      await tester.tap(copy);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        copied,
        contains('WebView2 Runtime = installed (131.0.2903.86) [filesystem]'),
      );
      expect(copied, contains('WebView sniff = '));
    });

    testWidgets('shows missing state and triggers official install action', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
      var installClicks = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiagnosticsPane(
              controller: controller,
              enhancementStatus: status,
              snapshotLoader: () async => const StartupEnvironmentSnapshot(
                status: StartupStatus.ready,
              ),
              webViewRuntimeProbe: () async => (
                installed: false,
                version: null,
                label: '未安装（点击安装官方运行组件）',
                diagnosticsLine: 'WebView2 Runtime = missing [none]',
              ),
              onInstallWebViewRuntime: () async {
                installClicks++;
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('未安装（点击安装官方运行组件）'), findsOneWidget);
      final button = find.byKey(
        const ValueKey<String>('diagnostics-install-webview2'),
      );
      expect(button, findsOneWidget);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(installClicks, 1);
      expect(find.textContaining('Microsoft 官方 WebView2 下载页'), findsOneWidget);
    });
  });

  group('F6 RepositoryDownloadSession lifecycle', () {
    Future<({Directory root, SqliteLibraryRepository repo})> openRepo() async {
      final root = await Directory.systemTemp.createTemp('vela_repo_close_');
      final data = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': root.path});
      final repo = await SqliteLibraryRepository.open(data);
      return (root: root, repo: repo);
    }

    for (final scenario in [
      'success',
      'download',
      'confirm',
      'retry',
      'cancel',
      'dispose',
      'stale',
      'mismatch',
      'injected',
      'shared',
    ]) {
      testWidgets('preview session $scenario', (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200, 1500));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final env = (await tester.runAsync(openRepo))!;
        try {
          final closes = <int>[];
          final requests = <List<String>>[];
          final usedAfterClose = <Uri>[];
          final release = Completer<void>();
          final delayed = ['cancel', 'dispose', 'stale'].contains(scenario);
          var confirming = false;
          var retry = scenario == 'retry';
          final fetcher = _ScriptedFetcher((uri) async {
            final file = uri.pathSegments.last;
            if (file == 'index.json') {
              if (confirming && scenario == 'confirm') {
                throw StateError('index');
              }
            } else {
              if (delayed) await release.future;
              if (scenario == 'download') throw StateError('download');
              if (retry) {
                retry = false;
                return StreamRepositoryFetchResponse.failure(
                  'unreachable',
                  'offline',
                );
              }
            }
            final name = file.split('.').first;
            final body = file == 'index.json'
                ? {
                    'collections': {
                      for (final id in ['alpha', 'beta'])
                        id: [
                          {'name': id, 'version': '1', 'useNativePlayer': true},
                        ],
                    },
                  }
                : {
                    'name': name,
                    'version': '1',
                    'api': '10',
                    'type': 'anime',
                    'baseURL': 'https://$name.example.invalid/',
                    'muliSources': true,
                    'useNativePlayer': true,
                    'searchURL':
                        'https://$name.example.invalid/find?q=@keyword',
                    'searchList': '//article',
                    'searchName': '//a',
                    'searchResult': '//a',
                    'chapterRoads': '//section',
                    'chapterResult': '//a',
                  };
            return StreamRepositoryFetchResponse.success(
              statusCode: 200,
              headers: const {'content-type': 'application/json'},
              bodyBytes: utf8.encode(jsonEncode(body)),
              uri: uri,
            );
          });
          await tester.pumpWidget(
            MaterialApp(
              home: VelaAppearanceScope(
                tokens: VelaVisualTokens.fromPreferences(
                  AppearancePreferences.defaults,
                ),
                child: Scaffold(
                  body: StreamRepositoryBindingView(
                    repositoryResolver: () async => env.repo,
                    repositoryFetcher: scenario == 'injected' ? fetcher : null,
                    transportForTesting: (_) {
                      final id = closes.length;
                      closes.add(0);
                      requests.add([]);
                      return (
                        fetcher: _ScriptedFetcher((uri) {
                          if (closes[id] != 0) usedAfterClose.add(uri);
                          requests[id].add(uri.pathSegments.last);
                          return fetcher.fetch(uri, maxBytes: 65536);
                        }),
                        close: () => closes[id]++,
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await _settle(tester);
          final state = tester.state<InstallPreviewActions>(
            find.byType(StreamRepositoryBindingView),
          );
          final location = StreamRepositoryLocation.parse(
            'https://rules.example.invalid/repo/',
          );
          if (scenario == 'shared') {
            await expectLater(
              state.withRepositoryClient<void>(location, (owner) async {
                await state.fetchRemote(location: location, sharedClient: owner);
                expect(requests, [['index.json']]);
                expect(closes, [0]);
                throw StateError('owner failed after nested fetch');
              }),
              throwsStateError,
            );
            expect(closes, [1]);
            await tester.pumpWidget(const SizedBox.shrink());
            expect(closes, [1]);
            return;
          }
          await state.fetchRemote(
            location: location,
            sharedClient: StreamRepositoryClient(fetcher: fetcher),
          );
          expect(closes, isEmpty);
          expect(
            state.repoSessions,
            hasLength(1),
            reason: state.repoErrorMessage,
          );
          final session = state.repoSessions.values.single;
          final operation = state.runPreviewSelection(
            StreamRepositorySelectionRequest(
              refs: [
                for (final entry in session.index.entries)
                  StreamRepositoryCandidateRef(
                    repositoryId: session.repositoryId,
                    collectionId: session.collectionIds[entry.collection]!,
                    name: scenario == 'mismatch' && entry.name == 'beta'
                        ? 'missing'
                        : entry.name,
                  ),
              ],
            ),
          );
          if (delayed) {
            await tester.pump();
            expect(requests.single, ['alpha.json']);
            if (scenario == 'cancel') await state.cancelLoading();
            if (scenario == 'stale') state.repoGeneration++;
            if (scenario == 'dispose') {
              await tester.pumpWidget(const SizedBox.shrink());
            }
            release.complete();
          }
          await operation;
          final injected = scenario == 'injected';
          expect(closes, injected ? isEmpty : equals([1]));
          if (delayed || scenario == 'mismatch') {
            expect(state.repoPendingInstall, isNull);
            expect(requests.single, ['alpha.json']);
          } else if (scenario == 'download') {
            // The fetch boundary converts transport throws to retryable rows.
            expect(requests.single, ['alpha.json', 'beta.json']);
            expect(state.repoInstallPreview!.entries, hasLength(2));
            expect(
              state.repoInstallPreview!.entries.every(
                (e) => e.isRetryable && !e.qualified,
              ),
              isTrue,
            );
          } else {
            expect(
              state.repoPendingInstall?.groups,
              hasLength(2),
              reason: state.repoErrorMessage,
            );
            if (!injected) expect(requests.single, ['alpha.json', 'beta.json']);
            if (scenario == 'retry') {
              await state.retryPreviewFailure(
                state.repoInstallPreview!.entries.firstWhere(
                  (e) => e.isRetryable,
                ),
              );
              expect(closes, [1, 1]);
              expect(requests.last, ['alpha.json']);
            }
            expect(
              state.repoInstallPreview!.entries.where((e) => e.qualified),
              hasLength(2),
            );
            if (scenario == 'confirm' || scenario == 'success') {
              confirming = true;
              final confirmation = state.confirmInstallPreview();
              await _settle(tester);
              await confirmation;
              if (scenario == 'confirm') {
                expect(state.repoErrorMessage, isNotNull);
                expect(state.repoInstallResult, isNull);
                expect(requests.last, ['index.json']);
                expect(closes, [1, 1]);
              } else {
                expect(
                  state.repoInstallResult?.added,
                  2,
                  reason: state.repoErrorMessage,
                );
                expect(requests.last, [
                  'index.json',
                  'alpha.json',
                  'index.json',
                  'beta.json',
                ]);
                expect(closes, [1, 1]);
              }
            }
          }
          final beforeDispose = closes.toList();
          await tester.pumpWidget(const SizedBox.shrink());
          expect(closes, beforeDispose);
          expect(usedAfterClose, isEmpty);
        } finally {
          final closing = env.repo.close();
          await _settle(tester);
          await closing;
          await tester.runAsync(() => env.root.delete(recursive: true));
        }
      });
    }

    for (final shouldThrow in <bool>[false, true]) {
      testWidgets(
        'closes default session in finally (shouldThrow=$shouldThrow)',
        (WidgetTester tester) async {
          await tester.binding.setSurfaceSize(const Size(1200, 1500));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final env = (await tester.runAsync(openRepo))!;
          addTearDown(() async {
            if (await env.root.exists()) await env.root.delete(recursive: true);
          });
          var opened = 0;
          var closed = 0;
          await tester.pumpWidget(
            MaterialApp(
              home: VelaAppearanceScope(
                tokens: VelaVisualTokens.fromPreferences(
                  AppearancePreferences.defaults,
                ),
                child: Scaffold(
                  body: StreamRepositoryBindingView(
                    repositoryResolver: () async => env.repo,
                    initialTab: StreamRepositoryTab.manage,
                    transportForTesting: (host) {
                      opened++;
                      return (
                        fetcher: _ScriptedFetcher((uri) async {
                          if (shouldThrow) throw StateError('boom');
                          return StreamRepositoryFetchResponse.failure(
                            'http_error',
                            'offline',
                            statusCode: 503,
                          );
                        }),
                        close: () => closed++,
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await _settle(tester);

          final input = find.byKey(
            const ValueKey<String>('repository-https-field'),
          );
          await tester.ensureVisible(input);
          await tester.enterText(input, 'https://rules.example.invalid/repo/');
          final submit = find.byKey(
            const ValueKey<String>('repository-https-review'),
          );
          await tester.ensureVisible(submit);
          await tester.tap(submit);
          await _settle(tester);

          final confirm = find.byKey(
            const ValueKey<String>('repository-network-confirm'),
          );
          expect(confirm, findsOneWidget);
          await tester.tap(confirm);
          await _settle(tester);

          expect(opened, 1);
          expect(closed, 1);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(env.repo.close);
        },
      );
    }

    testWidgets('uses injected repositoryFetcher without opening default session', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final env = (await tester.runAsync(openRepo))!;
      addTearDown(() async {
        if (await env.root.exists()) await env.root.delete(recursive: true);
      });
      var opened = 0;
      var closed = 0;
      var injectedCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: StreamRepositoryBindingView(
                repositoryResolver: () async => env.repo,
                initialTab: StreamRepositoryTab.manage,
                repositoryFetcher: _ScriptedFetcher((_) async {
                  injectedCalls++;
                  return StreamRepositoryFetchResponse.failure(
                    'http_error',
                    'offline',
                    statusCode: 503,
                  );
                }),
                transportForTesting: (host) {
                  opened++;
                  return (
                    fetcher: _ScriptedFetcher(
                      (_) async => StreamRepositoryFetchResponse.failure(
                        'http_error',
                        'unexpected',
                      ),
                    ),
                    close: () => closed++,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await _settle(tester);

      final input = find.byKey(const ValueKey<String>('repository-https-field'));
      await tester.ensureVisible(input);
      await tester.enterText(input, 'https://rules.example.invalid/repo/');
      final submit = find.byKey(const ValueKey<String>('repository-https-review'));
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey<String>('repository-network-confirm')));
      await _settle(tester);

      expect(injectedCalls, 1);
      expect(opened, 0);
      expect(closed, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(env.repo.close);
    });
  });
}
