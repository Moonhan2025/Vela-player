import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';

const _repoA = 'repo-a';

List<Map<String, Object?>> _rawIndex({int count = 13}) =>
    <Map<String, Object?>>[
      for (var i = 1; i <= count; i++)
        <String, Object?>{
          'name': 'sample_rule_${i.toString().padLeft(2, '0')}',
          'version': '1.$i.0',
          'useNativePlayer': i.isEven,
          'antiCrawlerEnabled': false,
          'author': 'fixture_author_$i',
          'lastUpdate': '2026-12-${i.toString().padLeft(2, '0')}',
        },
    ];

List<StreamRepositoryEntry> _entries() =>
    const StreamRepositoryIndexParser()
        .parseJson(jsonEncode(_rawIndex()))
        .entries;

StreamRepositoryViewData _repo({
  String id = _repoA,
  String name = '样本仓库甲',
  bool enabled = true,
  StreamRepositoryStatus status = StreamRepositoryStatus.ready,
  String? statusMessage,
  bool canRollback = false,
  List<StreamRepositoryEntry>? entries,
}) => StreamRepositoryViewData(
  repositoryId: id,
  displayName: name,
  locationLabel: 'https://repo.example.invalid/rules/',
  enabled: enabled,
  status: status,
  statusMessage: statusMessage,
  canRollback: canRollback,
  entries: entries ?? _entries(),
);

StreamRepositorySourceViewData _source(
  StreamRepositoryEntry entry, {
  String repositoryId = _repoA,
  String repositoryName = '样本仓库甲',
  String collectionId = 'collection-1',
  String collectionName = '默认集合',
  String? itemId,
  String maintainerDeclaration = '作者自述，未获 Vela 审核',
  bool compatible = true,
  bool authorized = true,
  String? authorizationLabel = '未核准',
  DateTime? lastPlayedAt,
  String? installedVersion,
  bool paused = false,
  bool preferred = false,
  bool readOnly = false,
  bool blocked = false,
  bool repositoryEnabled = true,
}) => StreamRepositorySourceViewData(
  repositoryId: repositoryId,
  repositoryName: repositoryName,
  entry: entry,
  collectionId: collectionId,
  collectionName: collectionName,
  itemId: itemId,
  maintainerDeclaration: maintainerDeclaration,
  compatible: compatible,
  authorized: authorized,
  authorizationLabel: authorizationLabel,
  lastPlayedAt: lastPlayedAt,
  installedVersion: installedVersion,
  paused: paused,
  preferred: preferred,
  readOnly: readOnly,
  blocked: blocked,
  repositoryEnabled: repositoryEnabled,
);

StreamRepositoryPreviewEntry _previewEntry({
  required StreamRepositoryPreviewKind kind,
  required String name,
  String? version,
  String? message,
  bool permissionExpansion = false,
  bool retryable = false,
  String? repositoryId,
  String? collectionId,
}) => StreamRepositoryPreviewEntry(
  kind: kind,
  name: name,
  version: version,
  message: message,
  permissionExpansion: permissionExpansion,
  retryable: retryable,
  repositoryId: repositoryId,
  collectionId: collectionId,
);

Future<void> _pumpView(
  WidgetTester tester,
  StreamRepositoryViewModel model, {
  Key? viewKey,
  ValueChanged<String>? onReviewHttpsRepository,
  VoidCallback? onPickDirectRuleFiles,
  VoidCallback? onPasteDirectRuleText,
  ValueChanged<String>? onRefreshRepository,
  void Function(String repositoryId, bool enabled)? onToggleRepositoryEnabled,
  void Function(String repositoryId, StreamRepositoryRemovalAction action)?
  onRemoveRepository,
  ValueChanged<String>? onRollbackRepository,
  ValueChanged<StreamRepositorySelectionRequest>? onPreviewSelection,
  ValueChanged<StreamRepositoryPreviewEntry>? onRetryInstallFailed,
  VoidCallback? onConfirmInstallPreview,
  VoidCallback? onCancelInstallPreview,
  VoidCallback? onPauseAllInstalled,
  VoidCallback? onResumeAllInstalled,
  VoidCallback? onUpdateAllInstalled,
  void Function(String repositoryId, String collectionId, bool paused)?
  onToggleCollectionPaused,
  void Function(String repositoryId, String collectionId)? onUpdateCollection,
  void Function(StreamRepositoryItemRef ref, bool paused)?
  onToggleInstalledPaused,
  ValueChanged<StreamRepositoryItemRef>? onOverrideInstalled,
  void Function(StreamRepositoryItemRef ref, int toIndex)? onMoveInstalled,
  VoidCallback? onOpenShare,
  VoidCallback? onExportShare,
  VoidCallback? onRetryNetwork,
  VoidCallback? onAddSourceAndContinue,
  VoidCallback? onCancelMissingSource,
  VoidCallback? onCancelLoading,
  VoidCallback? onContinueResult,
  VoidCallback? onDismissResult,
  Size size = const Size(1200, 1600),
  TextScaler textScaler = TextScaler.noScaling,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: textScaler),
        child: child!,
      ),
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences.defaults,
        ),
        child: Scaffold(
          body: StreamRepositoryView(
            key: viewKey,
            model: model,
            onReviewHttpsRepository: onReviewHttpsRepository,
            onPickDirectRuleFiles: onPickDirectRuleFiles,
            onPasteDirectRuleText: onPasteDirectRuleText,
            onRefreshRepository: onRefreshRepository,
            onToggleRepositoryEnabled: onToggleRepositoryEnabled,
            onRemoveRepository: onRemoveRepository,
            onRollbackRepository: onRollbackRepository,
            onPreviewSelection: onPreviewSelection,
            onRetryInstallFailed: onRetryInstallFailed,
            onConfirmInstallPreview: onConfirmInstallPreview,
            onCancelInstallPreview: onCancelInstallPreview,
            onPauseAllInstalled: onPauseAllInstalled,
            onResumeAllInstalled: onResumeAllInstalled,
            onUpdateAllInstalled: onUpdateAllInstalled,
            onToggleCollectionPaused: onToggleCollectionPaused,
            onUpdateCollection: onUpdateCollection,
            onToggleInstalledPaused: onToggleInstalledPaused,
            onOverrideInstalled: onOverrideInstalled,
            onMoveInstalled: onMoveInstalled,
            onOpenShare: onOpenShare,
            onExportShare: onExportShare,
            onRetryNetwork: onRetryNetwork,
            onAddSourceAndContinue: onAddSourceAndContinue,
            onCancelMissingSource: onCancelMissingSource,
            onCancelLoading: onCancelLoading,
            onContinueResult: onContinueResult,
            onDismissResult: onDismissResult,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('installed actions use collection positions at narrow width', (
    tester,
  ) async {
    final entries = _entries();
    final moves = <(String, int)>[];
    await _pumpView(
      tester,
      StreamRepositoryViewModel(
        initialTab: StreamRepositoryTab.installed,
        collections: [
          for (final n in [1, 3])
            StreamRepositoryCollectionViewData(
              repositoryId: _repoA,
              repositoryName: 'Fixture',
              collectionId: 'c$n',
              name: 'Group $n',
              paused: false,
              enabled: true,
              itemCount: n,
            ),
        ],
        installed: [
          for (final n in [1, 3])
            for (var i = 0; i < n; i++)
              _source(
                entries[i],
                collectionId: 'c$n',
                itemId: 'i$i',
                installedVersion: '1',
              ),
        ],
      ),
      size: const Size(360, 760),
      onMoveInstalled: (ref, i) => moves.add((ref.key, i)),
    );
    Finder action(String group, int i, String op) =>
        find.byKey(ValueKey('repository-installed-$op-$_repoA::$group::i$i'));
    for (final n in [1, 3]) {
      for (var i = 0; i < n; i++) {
        for (final op in ['top', 'bottom', 'up', 'down']) {
          final button = tester.widget(action('c$n', i, op));
          final enabled = button is IconButton
              ? button.onPressed != null
              : (button as OutlinedButton).onPressed != null;
          expect(enabled, op == 'top' || op == 'up' ? i > 0 : i < n - 1);
        }
      }
    }
    for (final op in ['up', 'down', 'top', 'bottom']) {
      await _tapVisible(tester, action('c3', 1, op));
    }
    expect(moves, [
      for (final i in [0, 2, 0, 2]) ('$_repoA::c3::i1', i),
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'empty state offers HTTPS review, direct file/paste entries and help without auto callbacks',
    (tester) async {
      final https = <String>[];
      var picks = 0;
      await _pumpView(
        tester,
        StreamRepositoryViewModel(),
        onReviewHttpsRepository: https.add,
        onPickDirectRuleFiles: () => picks += 1,
        onPasteDirectRuleText: () => picks += 1,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-noConfiguration')),
        findsOneWidget,
      );
      expect(find.textContaining('尚未配置来源仓库'), findsOneWidget);
      expect(https, isEmpty);
      expect(picks, 0);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
      expect(find.byKey(const ValueKey<String>('repository-https-error')), findsOneWidget);
      expect(https, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey<String>('repository-https-field')),
        '  https://repo.example.invalid/rules/  ',
      );
      await tester.pump();
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-https-review')));
      expect(https, ['https://repo.example.invalid/rules/']);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-direct-pick-file')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-direct-paste')));
      expect(picks, 2);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-help-toggle')));
      final help = find.byKey(const ValueKey<String>('repository-help-panel'));
      expect(help, findsOneWidget);
      expect(find.descendant(of: help, matching: find.textContaining('订阅后会自动检查更新')), findsOneWidget);
      expect(find.descendant(of: help, matching: find.textContaining('<name>.json')), findsOneWidget);
      expect(find.descendant(of: help, matching: find.textContaining('不提供默认仓库或推荐')), findsOneWidget);
    },
  );

  testWidgets(
    'discovery separates four columns and previews all eligible or single eligible composite refs',
    (tester) async {
      final entries = _entries();
      final sources = <StreamRepositorySourceViewData>[
        _source(
          entries[0],
          maintainerDeclaration: '作者自述，未获 Vela 审核',
          compatible: true,
          authorized: true,
          authorizationLabel: '未核准',
          lastPlayedAt: DateTime(2026, 12, 17, 9, 30),
          installedVersion: '1.0.0',
        ),
        _source(entries[1], compatible: true, authorized: false, blocked: true),
        _source(entries[2], compatible: false, authorized: true),
        _source(entries[3], compatible: true, authorized: true),
      ];
      final requests = <StreamRepositorySelectionRequest>[];
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          sources: sources,
        ),
        onPreviewSelection: requests.add,
      );
      expect(find.textContaining('索引不代表可播放'), findsOneWidget);
      expect(find.textContaining('不按热度'), findsOneWidget);
      const alphaKey = 'repo-a::collection-1::sample_rule_01';
      const betaKey = 'repo-a::collection-1::sample_rule_02';
      const gammaKey = 'repo-a::collection-1::sample_rule_03';
      const deltaKey = 'repo-a::collection-1::sample_rule_04';
      final maintainer = find.byKey(
        const ValueKey<String>('repository-maintainer-$alphaKey'),
      );
      expect(
        find.descendant(of: maintainer, matching: find.textContaining('fixture_author_1')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('repository-compatible-$alphaKey')),
          matching: find.text('兼容'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('repository-authorized-$alphaKey')),
          matching: find.text('未核准'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('repository-recent-$alphaKey')),
          matching: find.textContaining('2026-12-17 09:30'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Checkbox>(
              find.byKey(const ValueKey<String>('repository-select-$alphaKey')),
            )
            .onChanged,
        isNotNull,
      );
      expect(
        tester
            .widget<Checkbox>(
              find.byKey(const ValueKey<String>('repository-select-$betaKey')),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<Checkbox>(
              find.byKey(const ValueKey<String>('repository-select-$gammaKey')),
            )
            .onChanged,
        isNull,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-select-all-eligible')),
      );
      expect(find.textContaining('已选 2 项'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-selected')),
      );
      expect(requests.single.refs.map((ref) => ref.name), <String>['sample_rule_01', 'sample_rule_04']);
      expect(requests.single.refs.every((ref) => ref.collectionId == 'collection-1'), isTrue);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-clear-selection')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-select-$deltaKey')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-preview-selected')));
      expect(requests.last.refs.single.name, 'sample_rule_04');
    },
  );

  testWidgets(
    'preview counts, retry, permission ack and manual confirm/cancel; installed collections and items use composite refs',
    (tester) async {
      final retried = <StreamRepositoryPreviewEntry>[];
      var confirms = 0;
      var cancels = 0;
      final preview = StreamRepositoryPreview(
        entries: <StreamRepositoryPreviewEntry>[
          _previewEntry(kind: StreamRepositoryPreviewKind.added, name: 'sample_rule_05', version: '1.5.0'),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.updated,
            name: 'sample_rule_01',
            version: '1.1.0',
            permissionExpansion: true,
            repositoryId: 'repo-a',
            collectionId: 'collection-1',
          ),
          _previewEntry(kind: StreamRepositoryPreviewKind.removed, name: 'sample_rule_02'),
          _previewEntry(kind: StreamRepositoryPreviewKind.duplicate, name: 'sample_rule_03'),
          _previewEntry(kind: StreamRepositoryPreviewKind.conflict, name: 'sample_rule_04'),
          _previewEntry(kind: StreamRepositoryPreviewKind.failed, name: 'sample_rule_06', retryable: true, repositoryId: 'repo-a', collectionId: 'collection-1'),
        ],
      );
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          installPreview: preview,
        ),
        onRetryInstallFailed: retried.add,
        onConfirmInstallPreview: () => confirms += 1,
        onCancelInstallPreview: () => cancels += 1,
      );
      expect(find.text('新增 1'), findsOneWidget);
      expect(find.text('变化 1'), findsOneWidget);
      expect(find.text('下架 1'), findsOneWidget);
      expect(find.text('重复 1'), findsOneWidget);
      expect(find.text('冲突 1'), findsOneWidget);
      expect(find.text('失败 1'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-permission-expansion')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey<String>('repository-confirm-preview')),
            )
            .onPressed,
        isNull,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-retry-5')),
      );
      expect(retried.single.name, 'sample_rule_06');
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-permission-ack')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-confirm-preview')));
      expect(confirms, 1);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-cancel-preview')));
      expect(cancels, 1);
    },
  );

  testWidgets(
    'manage actions cover refresh, enable/disable, rollback and three-way remove; installed actions use itemId refs',
    (tester) async {
      final entries = _entries();
      final refreshes = <String>[];
      final toggles = <(String, bool)>[];
      final removals = <(String, StreamRepositoryRemovalAction)>[];
      final rollbacks = <String>[];
      final collectionPauses = <(String, String, bool)>[];
      final itemPauses = <(StreamRepositoryItemRef, bool)>[];
      final overrides = <StreamRepositoryItemRef>[];
      final moves = <(StreamRepositoryItemRef, int)>[];
      final installed = <StreamRepositorySourceViewData>[
        _source(entries[0], itemId: 'item-1', installedVersion: entries[0].version),
        _source(entries[3], itemId: 'item-2', installedVersion: entries[3].version, compatible: false, authorized: false),
      ];
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[
            _repo(canRollback: true),
            _repo(
              id: 'repo-b',
              name: '样本仓库乙',
              enabled: false,
              status: StreamRepositoryStatus.networkFailure,
              statusMessage: '网络失败，请重试',
            ),
          ],
          collections: const <StreamRepositoryCollectionViewData>[
            StreamRepositoryCollectionViewData(
              repositoryId: _repoA,
              repositoryName: '样本仓库甲',
              collectionId: 'collection-1',
              name: '默认集合',
              paused: false,
              enabled: true,
              itemCount: 2,
            ),
          ],
          installed: installed,
          initialTab: StreamRepositoryTab.installed,
        ),
        onRefreshRepository: refreshes.add,
        onToggleRepositoryEnabled: (id, enabled) => toggles.add((id, enabled)),
        onRemoveRepository: (id, action) => removals.add((id, action)),
        onRollbackRepository: rollbacks.add,
        onToggleCollectionPaused: (repo, collection, paused) =>
            collectionPauses.add((repo, collection, paused)),
        onToggleInstalledPaused: (ref, paused) => itemPauses.add((ref, paused)),
        onOverrideInstalled: overrides.add,
        onMoveInstalled: (ref, toIndex) => moves.add((ref, toIndex)),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-collection-toggle-repo-a::collection-1')),
      );
      expect(collectionPauses, [('repo-a', 'collection-1', true)]);
      const firstKey = 'repo-a::collection-1::item-1';
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-installed-toggle-$firstKey')));
      expect(itemPauses.single.$1.itemId, 'item-1');
      expect(itemPauses.single.$2, isTrue);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-installed-override-$firstKey')));
      expect(overrides.single.itemId, 'item-1');
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-installed-down-$firstKey')));
      expect(moves.single.$1.itemId, 'item-1');
      expect(moves.single.$2, 1);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-tab-manage')));
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-refresh-repo-a')));
      expect(refreshes, ['repo-a']);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-toggle-repo-b')));
      expect(toggles, [('repo-b', true)]);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-rollback-repo-a')));
      expect(rollbacks, ['repo-a']);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-remove-repo-a')));
      expect(find.byKey(const ValueKey<String>('repository-remove-keep')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-remove-disable')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-remove-all')), findsOneWidget);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-remove-keep')));
      expect(removals, [('repo-a', StreamRepositoryRemovalAction.keepSources)]);
    },
  );

  testWidgets(
    'loading cancel, source states and explicit add-and-continue/cancel callbacks work',
    (tester) async {
      var cancels = 0;
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          isLoading: true,
          loadingStageLabel: '正在读取仓库索引…',
          actionErrorMessage: '网络失败',
        ),
        onCancelLoading: () => cancels += 1,
      );
      expect(find.text('正在读取仓库索引…'), findsOneWidget);
      expect(find.text('网络失败'), findsOneWidget);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-cancel-loading')));
      expect(cancels, 1);

      var retried = 0;
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          sourceStateOverride: StreamRepositorySourceState.networkFailure,
        ),
        viewKey: const ValueKey<String>('network'),
        onRetryNetwork: () => retried += 1,
      );
      expect(find.byKey(const ValueKey<String>('repository-source-state-networkFailure')), findsOneWidget);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-retry-network')));
      expect(retried, 1);

      var added = 0;
      var missingCancels = 0;
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          sourceStateOverride: StreamRepositorySourceState.noEpisodeSource,
        ),
        viewKey: const ValueKey<String>('missing'),
        onAddSourceAndContinue: () => added += 1,
        onCancelMissingSource: () => missingCancels += 1,
      );
      expect(find.textContaining('本集暂无可用来源'), findsOneWidget);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-cancel-missing')));
      expect(missingCancels, 1);
      expect(added, 0);
      await _tapVisible(tester, find.byKey(const ValueKey<String>('repository-add-and-continue')));
      expect(added, 1);
    },
  );

  testWidgets(
    'mixed 13-item preview shows a dedicated scrollable stage with a fixed visible action bar and semantics',
    (tester) async {
      final entries = _entries();
      final preview = StreamRepositoryPreview(
        entries: <StreamRepositoryPreviewEntry>[
          for (var i = 0; i < 4; i++)
            _previewEntry(
              kind: StreamRepositoryPreviewKind.added,
              name: 'sample_rule_${i + 1}',
              version: '1.0.$i',
            ),
          for (var i = 0; i < 3; i++)
            _previewEntry(
              kind: StreamRepositoryPreviewKind.updated,
              name: 'updated_rule_$i',
              version: '2.0.$i',
              permissionExpansion: i == 0,
              repositoryId: _repoA,
              collectionId: 'collection-1',
            ),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.removed,
            name: 'removed_rule',
            version: '1.0.0',
          ),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.duplicate,
            name: 'duplicate_rule',
            version: '1.0.0',
          ),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.conflict,
            name: 'conflict_rule',
            version: '1.0.0',
            message: '同名冲突',
          ),
          for (var i = 0; i < 2; i++)
            _previewEntry(
              kind: StreamRepositoryPreviewKind.failed,
              name: 'failed_rule_$i',
              version: '1.0.0',
              retryable: true,
              repositoryId: _repoA,
              collectionId: 'collection-1',
            ),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.excluded,
            name: 'excluded_rule',
            message: '已排除',
          ),
        ],
      );
      expect(preview.entries, hasLength(13));
      var confirms = 0;
      var cancels = 0;
      final handle = tester.ensureSemantics();
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          sources: <StreamRepositorySourceViewData>[
            for (final entry in entries) _source(entry),
          ],
          installPreview: preview,
        ),
        size: const Size(820, 620),
        textScaler: const TextScaler.linear(1.35),
        onConfirmInstallPreview: () => confirms += 1,
        onCancelInstallPreview: () => cancels += 1,
        onRetryInstallFailed: (_) {},
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey<String>('repository-preview-stage')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-preview-list')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-preview-action-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-select-all-eligible')), findsNothing);
      expect(find.bySemanticsLabel(RegExp('安装预览')), findsWidgets);
      expect(find.bySemanticsLabel(RegExp('预览操作条')), findsWidgets);

      expect(find.byKey(const ValueKey<String>('repository-preview-count-success')), findsOneWidget);
      expect(find.textContaining('成功 8'), findsWidgets);
      expect(find.textContaining('排除 1'), findsWidgets);
      expect(find.textContaining('失败 2'), findsWidgets);
      expect(find.textContaining('新增 4'), findsWidgets);
      expect(find.textContaining('变化 3'), findsWidgets);
      expect(find.byKey(const ValueKey<String>('repository-preview-recheck-status')), findsOneWidget);
      expect(find.textContaining('需要确认'), findsWidgets);
      expect(find.byKey(const ValueKey<String>('repository-permission-expansion')), findsOneWidget);

      final actionBar = find.byKey(const ValueKey<String>('repository-preview-action-bar'));
      final actionRect = tester.getRect(actionBar);
      expect(actionRect.bottom, lessThanOrEqualTo(620));
      expect(actionRect.left, greaterThanOrEqualTo(0));
      expect(actionRect.right, lessThanOrEqualTo(820));
      expect(find.byKey(const ValueKey<String>('repository-permission-ack')).hitTestable(), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-cancel-preview')).hitTestable(), findsOneWidget);
      final confirmFinder = find.byKey(const ValueKey<String>('repository-confirm-preview'));
      expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNull);

      final listFinder = find.byKey(const ValueKey<String>('repository-preview-list'));
      final scrollableFinder = find.descendant(
        of: listFinder,
        matching: find.byType(Scrollable),
      );
      expect(scrollableFinder, findsOneWidget);
      final position = tester.state<ScrollableState>(scrollableFinder).position;
      expect(position.maxScrollExtent, greaterThan(0));
      await tester.drag(listFinder, Offset(0, -position.maxScrollExtent - 80));
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(find.byKey(const ValueKey<String>('repository-preview-entry-12')), findsOneWidget);
      expect(actionBar.hitTestable(), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('repository-permission-ack')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Checkbox>(
              find.byKey(const ValueKey<String>('repository-permission-ack')),
            )
            .value,
        isTrue,
      );
      expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNotNull);
      expect(confirmFinder.hitTestable(), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('repository-cancel-preview')));
      await tester.pumpAndSettle();
      expect(cancels, 1);
      await tester.tap(confirmFinder);
      await tester.pumpAndSettle();
      expect(confirms, 1);
      expect(tester.takeException(), isNull);
      handle.dispose();
    },
  );

  testWidgets(
    'result stage shows summary and only shows add-and-continue when an explicit intent exists',
    (tester) async {
      var continues = 0;
      var dismisses = 0;
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          installResult: StreamRepositoryResult(
            title: '安装结果',
            message: '已安装 1 项播放来源。',
            added: 1,
            canContinue: true,
          ),
        ),
        size: const Size(640, 480),
        textScaler: const TextScaler.linear(1.25),
        onContinueResult: () => continues += 1,
        onDismissResult: () => dismisses += 1,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey<String>('repository-result-stage')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-result-summary')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('repository-result-count-success')), findsOneWidget);
      expect(find.textContaining('成功 1'), findsWidgets);
      final continueFinder = find.byKey(
        const ValueKey<String>('repository-result-add-and-continue'),
      );
      expect(continueFinder, findsOneWidget);
      expect(find.text('添加并继续'), findsOneWidget);
      expect(continueFinder.hitTestable(), findsOneWidget);
      await tester.tap(continueFinder);
      await tester.pumpAndSettle();
      expect(continues, 1);
      await tester.tap(find.byKey(const ValueKey<String>('repository-result-done')));
      await tester.pumpAndSettle();
      expect(dismisses, 1);

      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          installResult: StreamRepositoryResult(
            title: '安装结果',
            message: '已安装 1 项播放来源。',
            added: 1,
            canContinue: false,
          ),
        ),
        viewKey: const ValueKey<String>('result-normal'),
        size: const Size(640, 480),
        onContinueResult: () => continues += 1,
        onDismissResult: () => dismisses += 1,
      );
      expect(find.byKey(const ValueKey<String>('repository-result-stage')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('repository-result-add-and-continue')),
        findsNothing,
      );
      expect(find.text('添加并继续'), findsNothing);
      expect(continues, 1);
      await tester.tap(find.byKey(const ValueKey<String>('repository-result-done')));
      await tester.pumpAndSettle();
      expect(dismisses, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'zero qualified preview disables confirm and keeps failed/conflict/excluded reasons and retry/cancel',
    (tester) async {
      var confirms = 0;
      var cancels = 0;
      final retried = <StreamRepositoryPreviewEntry>[];
      final preview = StreamRepositoryPreview(
        entries: <StreamRepositoryPreviewEntry>[
          _previewEntry(
            kind: StreamRepositoryPreviewKind.failed,
            name: 'missing-file',
            message: '服务器返回错误状态 · httpError',
            retryable: true,
          ),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.conflict,
            name: 'xpath-miss',
            message: '重复条目 · duplicateEntry',
          ),
          _previewEntry(
            kind: StreamRepositoryPreviewKind.excluded,
            name: '../escape',
            message: '规则名不安全 · unsafeRuleName',
          ),
        ],
      );
      expect(preview.qualifiedCount, 0);
      await _pumpView(
        tester,
        StreamRepositoryViewModel(
          repositories: <StreamRepositoryViewData>[_repo()],
          installPreview: preview,
        ),
        size: const Size(720, 520),
        onConfirmInstallPreview: () => confirms += 1,
        onCancelInstallPreview: () => cancels += 1,
        onRetryInstallFailed: retried.add,
      );
      expect(find.text('合格 0'), findsOneWidget);
      expect(find.textContaining('没有可应用的合格播放来源'), findsOneWidget);
      expect(find.textContaining('不会写入任何配置'), findsWidgets);
      expect(find.text('不应用'), findsNWidgets(3));
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey<String>('repository-confirm-preview')),
            )
            .onPressed,
        isNull,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-preview-retry-0')),
      );
      expect(retried.single.name, 'missing-file');
      await tester.tap(
        find.byKey(const ValueKey<String>('repository-cancel-preview')),
      );
      await tester.pumpAndSettle();
      expect(cancels, 1);
      expect(confirms, 0);
      expect(tester.takeException(), isNull);
    },
  );
}
