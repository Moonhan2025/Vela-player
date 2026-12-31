import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart' show LocalMediaClassifier;
import 'package:vela_desktop/src/app/stream_play/management_index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';
import 'package:vela_desktop/src/ui/workspace/package_review_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources_view.dart';

Finder _key(String key) => find.byKey(ValueKey<String>(key));

Widget _host(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(
      const AppearancePreferences(reduceMotion: true),
    ),
    child: Scaffold(body: child),
  ),
);

Widget _package(int revision, PackageReviewCommitCallback commit) =>
    _host(PackageReviewView(
      input: PackageReviewInput.fromClassified(
        packageId: 'fixture',
        workId: 'work',
        workTitle: 'Fixture',
        revision: revision,
        classified: [
          LocalMediaClassifier.classify(
            filePath: 'media/Fixture/Fixture - 01.mkv',
            rootPath: 'media',
          ),
        ],
        chapters: const [
          PackageReviewChapter(chapterKey: 'e1', title: 'One', episodeNumber: 1),
        ],
      ),
      onCommit: commit,
      onRevertRevision: (_) async {},
    ));

Future<void> _tap(WidgetTester tester, String key) async {
  final target = _key(key);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _size(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

WorkspaceSourceEndpointModel _source(
  MediaSourceProtocol protocol, {
  ConnectionStatus? status,
  int count = 0,
  bool scanned = false,
}) => WorkspaceSourceEndpointModel(
  endpoint: MediaSourceEndpoint(
    endpointId: protocol.name,
    kind: MediaSourceKind.privateCloud,
    protocol: protocol,
    displayName: 'Fixture ${protocol.name}',
    baseUri: Uri.https('library.invalid', '/${'long-folder/' * 35}'),
    lastScannedAt: scanned ? DateTime.utc(2025, 1, 1) : null,
  ),
  availability: switch (status) {
    null => SourceItemAvailability.unknown,
    ConnectionStatus.ok => SourceItemAvailability.available,
    _ => SourceItemAvailability.offline,
  },
  seriesCount: count,
  episodeCount: count,
  connectionReport: status == null ? null : ConnectionReport(status: status),
);

Widget _sources(
  WorkspaceSourceEndpointModel source,
  ValueChanged<String> testConnection, {
  ValueChanged<WorkspaceSourceDraft>? save,
}) => _host(WorkspaceSourcesView(
  endpoints: [_source(MediaSourceProtocol.emby), source],
  selectedEndpointId: source.endpoint.endpointId,
  onSelectEndpoint: (_) => fail('status must preserve selection'),
  onTestConnection: testConnection,
  onSaveEndpoint: save,
));

void main() {
  testWidgets('an old scan without a probe cannot claim an online endpoint', (tester) async {
    await _size(tester);
    final cached = _source(MediaSourceProtocol.emby, scanned: true);
    await tester.pumpWidget(_host(WorkspaceSourcesView(
      endpoints: [
        WorkspaceSourceEndpointModel(
          endpoint: cached.endpoint,
          availability: SourceItemAvailability.available,
          seriesCount: 1,
        ),
      ],
      selectedEndpointId: 'emby',
      onSelectEndpoint: (_) {},
    )));
    expect(find.textContaining('在线'), findsNothing);
    expect(find.textContaining('已连接'), findsNothing);
    expect(find.text('Emby · 待检测 · 1 部'), findsOneWidget);
    expect(find.text('待检测'), findsOneWidget);
  });

  testWidgets('one failed endpoint is configured, never connected', (tester) async {
    await _size(tester);
    final failed = _source(MediaSourceProtocol.webdav, status: ConnectionStatus.unreachable);
    await tester.pumpWidget(_host(WorkspaceSourcesView(
      endpoints: [failed],
      selectedEndpointId: 'webdav',
      onSelectEndpoint: (_) {},
    )));
    expect(find.descendant(
      of: _key('workspace-source-item-webdav'),
      matching: find.textContaining('连接失败'),
    ), findsOneWidget);
    expect(find.textContaining('已连接'), findsNothing);
    expect(find.text('已配置 1 个片源 · 共索引 0 部番剧'), findsOneWidget);
  });

  testWidgets('empty library and mixed probe results keep per-card status', (tester) async {
    await _size(tester);
    Widget show(List<WorkspaceSourceEndpointModel> items) => _host(WorkspaceSourcesView(
      endpoints: items,
      selectedEndpointId: items.firstOrNull?.endpoint.endpointId,
      onSelectEndpoint: (_) {},
    ));
    await tester.pumpWidget(show([]));
    expect(find.text('已配置 0 个片源 · 共索引 0 部番剧'), findsOneWidget);
    expect(find.textContaining('尚未配置片源'), findsWidgets);
    await tester.pumpWidget(show([
      _source(MediaSourceProtocol.emby, status: ConnectionStatus.forbidden),
      _source(MediaSourceProtocol.webdav, status: ConnectionStatus.timeout),
      _source(MediaSourceProtocol.jellyfin, status: ConnectionStatus.ok, count: 2, scanned: true),
    ]));
    expect(find.text('已配置 3 个片源 · 共索引 2 部番剧'), findsOneWidget);
    for (final (id, label) in [
      ('emby', '无访问权限'), ('webdav', '连接失败'), ('jellyfin', '已连接'),
    ]) {
      expect(find.descendant(
        of: _key('workspace-source-item-$id'),
        matching: find.textContaining(label),
      ), findsOneWidget);
    }
    expect(find.textContaining('已连接'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('stale package confirmation never submits old output to a new revision', (tester) async {
    await _size(tester);
    final calls = <PackageReviewCommitRequest>[];
    Future<PackageReviewCommitResult> save(PackageReviewCommitRequest request) async {
      calls.add(request);
      return const PackageReviewCommitResult(revision: 4);
    }

    await tester.pumpWidget(_package(1, save));
    await _tap(tester, 'package-review-apply');
    await tester.pumpWidget(_package(2, save));
    await _tap(tester, 'package-review-confirm-apply');
    expect(calls, isEmpty);
    await _tap(tester, 'package-review-apply');
    await _tap(tester, 'package-review-confirm-apply');
    expect(calls.single.expectedRevision, 2);
    expect(tester.widget<FilledButton>(_key('package-review-apply')).onPressed, isNull);
  });

  testWidgets('late commit cannot enable revert after revision A to B to A', (tester) async {
    await _size(tester);
    final result = Completer<PackageReviewCommitResult>();
    var calls = 0;
    Future<PackageReviewCommitResult> save(PackageReviewCommitRequest request) {
      calls++;
      return result.future;
    }

    await tester.pumpWidget(_package(1, save));
    await _tap(tester, 'package-review-apply');
    // Commit deliberately remains pending. Its indeterminate spinner never settles.
    await tester.tap(_key('package-review-confirm-apply'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, 1);
    expect(tester.widget<FilledButton>(_key('package-review-apply')).onPressed, isNull);
    await tester.pumpWidget(_package(2, save));
    await tester.pumpWidget(_package(1, save));
    result.complete(const PackageReviewCommitResult(revision: 6));
    await tester.pumpAndSettle();
    expect(_key('package-review-revert'), findsNothing);
    expect(_key('package-review-success'), findsNothing);
  });

  testWidgets('same-frame activation opens a single confirmation', (tester) async {
    await _size(tester);
    await tester.pumpWidget(_package(1, (_) async => fail('cancelled')));
    final apply = tester.widget<FilledButton>(_key('package-review-apply')).onPressed!;
    apply();
    apply();
    await tester.pumpAndSettle();
    expect(_key('package-review-confirm-cancel'), findsOneWidget);
    await _tap(tester, 'package-review-confirm-cancel');
    expect(_key('package-review-confirm-apply'), findsNothing);
    expect(tester.widget<FilledButton>(_key('package-review-apply')).onPressed, isNotNull);
  });

  testWidgets('connection retry guards duplicate activation and preserves selected Jellyfin', (tester) async {
    await _size(tester);
    final calls = <String>[];
    // Offline projections only. Neither HTTP codes nor page completeness
    // are present on WorkspaceSourceEndpointModel.
    final failed = _source(
      MediaSourceProtocol.jellyfin,
      status: ConnectionStatus.protocolError,
      count: 1,
      scanned: true,
    );
    await tester.pumpWidget(_sources(failed, calls.add));
    final retry = _key('workspace-sources-test-connection');
    final click = tester.widget<OutlinedButton>(retry).onPressed!;
    click();
    click();
    await tester.pump();
    expect(calls, ['jellyfin']);
    expect(find.text('测试中…'), findsOneWidget);
    await tester.pumpWidget(_sources(failed, calls.add));
    expect(find.text('测试中…'), findsOneWidget);
    await tester.pumpWidget(_sources(_source(
      MediaSourceProtocol.jellyfin,
      status: ConnectionStatus.ok,
      count: 1,
      scanned: true,
    ), calls.add));
    expect(find.text('测试连接'), findsOneWidget);
    expect(find.textContaining('连接成功'), findsOneWidget);
    expect(find.textContaining('服务器响应异常'), findsNothing);
    expect(find.text('1 部 / 1 集'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WebDAV unknown, timeout with retained index and scanned empty stay distinct', (tester) async {
    await _size(tester);
    const protocol = MediaSourceProtocol.webdav;
    await tester.pumpWidget(_sources(_source(protocol), (_) {}));
    expect(find.text('未连接'), findsOneWidget);
    await tester.pumpWidget(_sources(_source(protocol,
      status: ConnectionStatus.timeout, count: 1, scanned: true,
    ), (_) {}));
    expect(find.textContaining('连接超时'), findsOneWidget);
    expect(find.textContaining('已有索引'), findsOneWidget);
    expect(find.text('重试连接'), findsOneWidget);
    await tester.pumpWidget(_sources(_source(protocol, status: ConnectionStatus.ok), (_) {}));
    expect(find.text('已连接 · 暂无索引'), findsNothing);
    await tester.pumpWidget(_sources(_source(protocol,
      status: ConnectionStatus.ok, scanned: true,
    ), (_) {}));
    expect(find.text('已连接 · 暂无索引'), findsOneWidget);
    expect(find.textContaining('连接超时'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('network credentials stay masked and never reach a local draft', (tester) async {
    await _size(tester);
    final drafts = <WorkspaceSourceDraft>[];
    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.webdav), (_) {}, save: drafts.add));
    await _tap(tester, 'workspace-sources-add-primary-cta');
    await _tap(tester, 'workspace-source-protocol-emby');
    for (final field in ['username', 'secret']) {
      final finder = _key('workspace-source-$field-field');
      await tester.enterText(finder, 'fixture-$field');
      expect(tester.widget<TextField>(finder).obscureText, isTrue);
    }
    await _tap(tester, 'workspace-source-protocol-localDirectory');
    await tester.enterText(_key('workspace-source-name-field'), 'Fixture');
    await tester.enterText(_key('workspace-source-location-field'), 'media');
    final button = _key('workspace-sources-save-button');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    final save = tester.widget<OutlinedButton>(button).onPressed!;
    await tester.tap(button);
    save();
    await tester.pumpAndSettle();
    expect(drafts.single.username, isNull);
    expect(drafts.single.secret, isNull);
  });

  testWidgets('late connection feedback cannot lock a different endpoint', (tester) async {
    await _size(tester);
    final calls = <String>[];
    final button = _key('workspace-sources-test-connection');
    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.jellyfin), calls.add));
    await tester.tap(button);
    await tester.pump();
    expect(find.text('测试中…'), findsOneWidget);
    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.webdav), calls.add));
    expect(find.text('测试连接'), findsOneWidget);
    await tester.tap(button);
    await tester.pump(const Duration(seconds: 60));
    await tester.pump();
    expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
    expect(find.textContaining('连接成功'), findsNothing);
    expect(find.text('未收到结果，重试'), findsOneWidget);
    expect(calls, ['jellyfin', 'webdav']);
    await tester.tap(button);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 60));
    expect(tester.takeException(), isNull);
  });

  testWidgets('async callback failure is retryable and late errors stay scoped', (tester) async {
    await _size(tester);
    final pending = Completer<void>();
    final button = _key('workspace-sources-test-connection');
    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.jellyfin), (_) async {
      throw StateError('fixture');
    }));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('测试失败，重试'), findsOneWidget);
    // Inspect the original contextual void closure without discarding a Future.
    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.jellyfin), (_) => pending.future));
    final view = find.byType(WorkspaceSourcesView);
    final inferred = tester.widget<WorkspaceSourcesView>(view).onTestConnection!;
    debugPrint(
      'ValueChanged fixture: ${inferred.runtimeType}, '
      'returns Future: ${inferred is Future<void> Function(String)}',
    );

    final calls = <String>[];
    Future<void> delayed(String id) {
      calls.add(id);
      return pending.future;
    }

    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.jellyfin), delayed));
    expect(tester.widget<WorkspaceSourcesView>(view).onTestConnection,
        isA<Future<void> Function(String)>());
    await tester.tap(button);
    await tester.pump();
    expect(calls, ['jellyfin']);
    expect(find.text('测试中…'), findsOneWidget);
    await tester.pumpWidget(_sources(_source(MediaSourceProtocol.webdav), (_) {}));
    pending.completeError(StateError('late failure'));
    await tester.pumpAndSettle();
    expect(find.text('测试失败，重试'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('source keyboard activation stays focused across a new report', (tester) async {
    await _size(tester);
    final selected = <String>[];
    Widget show(ConnectionStatus? status) => _host(WorkspaceSourcesView(
      endpoints: [_source(MediaSourceProtocol.emby, status: status)],
      selectedEndpointId: 'emby',
      onSelectEndpoint: selected.add,
    ));
    await tester.pumpWidget(show(null));
    final label = find.descendant(
      of: _key('workspace-source-item-emby'),
      matching: find.text('Fixture emby'),
    );
    final focus = Focus.of(tester.element(label));
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpWidget(show(ConnectionStatus.ok));
    expect(selected, ['emby']);
    expect(focus.hasPrimaryFocus, isTrue);
  });

  testWidgets('cached probe only marks preferred after successful save', (tester) async {
    await _size(tester);
    final rule = const StreamRuleImporter().importPayload({
      'name': 'Sample', 'version': '1', 'enabled': true,
      'baseUrl': 'https://fixture.example.test',
      'searchMode': 'xpath', 'searchURL': '/search?q=@keyword',
      'searchList': '//li', 'searchName': './/span/text()',
      'searchResult': './/a/@href', 'chapterMode': 'xpath',
      'chapterRoads': '//div', 'chapterResult': './a',
    }).entries.single.compiled!;
    final id = rule.document.id;
    var attempts = 0;
    final pending = Completer<void>();
    Widget probe() => _host(WorkSourceProbeSheet(
      workTitle: 'Fixture', rules: [rule], keywords: const ['Fixture'],
      probePool: const StreamSourceProbePool(),
      initialCachedResults: {
        id: StreamSourceProbeUpdate(
          ruleId: id, ruleName: rule.document.name, ruleVersion: rule.document.version,
          priorityIndex: 0, status: StreamSourceProbeStatus.empty,
        ),
      },
      onPlayItem: (_) => fail('no play'),
      onSetPreferredRule: (_, _) async {
        if (++attempts == 1) throw StateError('fixture failure');
        await pending.future;
      },
    ));
    for (var i = 0; i < 2; i++) {
      await tester.pumpWidget(probe());
      await _tap(tester, 'work-source-probe-menu-$id');
      await tester.tap(find.text('设为本作品偏好来源'));
      await tester.pumpAndSettle();
      expect(find.text('偏好'), findsNothing);
      expect(find.text(i == 0 ? '未确认偏好保存结果，请重新打开核对' : '正在保存偏好…'), findsOneWidget);
      if (i == 0) {
        expect(attempts, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    }
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('偏好'), findsOneWidget);
    expect(attempts, 2);
  });
}
