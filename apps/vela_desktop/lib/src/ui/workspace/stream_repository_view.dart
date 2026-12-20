import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/stream_repository_index.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';

enum StreamRepositoryTab {
  discover('发现来源'),
  installed('已安装'),
  manage('管理仓库');

  const StreamRepositoryTab(this.label);
  final String label;
}

enum StreamRepositoryStatus {
  idle('待刷新'),
  refreshing('刷新中'),
  ready('可用'),
  networkFailure('网络失败');

  const StreamRepositoryStatus(this.label);
  final String label;
}

enum StreamRepositorySourceState {
  ready('来源可用'),
  noConfiguration('无配置'),
  allDisabled('全停'),
  noEpisodeSource('本集无源'),
  networkFailure('网络失败');

  const StreamRepositorySourceState(this.label);
  final String label;
}

enum StreamRepositoryPreviewKind {
  added('新增'),
  updated('变化'),
  removed('下架'),
  duplicate('重复'),
  conflict('冲突'),
  failed('失败'),
  excluded('排除');

  const StreamRepositoryPreviewKind(this.label);
  final String label;
}

enum StreamRepositoryRemovalAction {
  keepSources('保留已安装并移除'),
  disableRepository('停用仓库'),
  removeSources('移除仓库与已安装');

  const StreamRepositoryRemovalAction(this.label);
  final String label;
}

@immutable
final class StreamRepositoryCollectionRef {
  const StreamRepositoryCollectionRef({
    required this.repositoryId,
    required this.collectionId,
  });

  final String repositoryId;
  final String collectionId;

  String get key => '$repositoryId::$collectionId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamRepositoryCollectionRef &&
          repositoryId == other.repositoryId &&
          collectionId == other.collectionId;

  @override
  int get hashCode => Object.hash(repositoryId, collectionId);
}

@immutable
final class StreamRepositoryItemRef {
  const StreamRepositoryItemRef({
    required this.repositoryId,
    required this.collectionId,
    required this.itemId,
  });

  final String repositoryId;
  final String collectionId;
  final String itemId;

  String get key => '$repositoryId::$collectionId::$itemId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamRepositoryItemRef &&
          repositoryId == other.repositoryId &&
          collectionId == other.collectionId &&
          itemId == other.itemId;

  @override
  int get hashCode => Object.hash(repositoryId, collectionId, itemId);
}

@immutable
final class StreamRepositoryViewData {
  StreamRepositoryViewData({
    required this.repositoryId,
    required this.displayName,
    this.locationLabel = '',
    this.enabled = true,
    this.status = StreamRepositoryStatus.ready,
    this.statusMessage,
    this.canRollback = false,
    List<StreamRepositoryEntry> entries = const <StreamRepositoryEntry>[],
  }) : entries = List<StreamRepositoryEntry>.unmodifiable(entries);

  final String repositoryId;
  final String displayName;
  final String locationLabel;
  final bool enabled;
  final StreamRepositoryStatus status;
  final String? statusMessage;
  final bool canRollback;
  final List<StreamRepositoryEntry> entries;
}

@immutable
final class StreamRepositoryCollectionViewData {
  const StreamRepositoryCollectionViewData({
    required this.repositoryId,
    required this.repositoryName,
    required this.collectionId,
    required this.name,
    required this.paused,
    required this.enabled,
    required this.itemCount,
  });

  final String repositoryId;
  final String repositoryName;
  final String collectionId;
  final String name;
  final bool paused;
  final bool enabled;
  final int itemCount;

  String get key => '$repositoryId::$collectionId';
}

@immutable
final class StreamRepositorySourceViewData {
  const StreamRepositorySourceViewData({
    required this.repositoryId,
    required this.repositoryName,
    required this.entry,
    this.collectionId = 'default',
    this.collectionName = '',
    this.itemId,
    this.maintainerDeclaration = '',
    this.compatible = false,
    this.authorized = false,
    this.authorizationLabel,
    this.repositoryEnabled = true,
    this.lastPlayedAt,
    this.installedVersion,
    this.paused = false,
    this.preferred = false,
    this.blocked = false,
    this.readOnly = false,
    this.manageable = true,
  });

  final String repositoryId;
  final String repositoryName;
  final StreamRepositoryEntry entry;
  final String collectionId;
  final String collectionName;
  final String? itemId;
  final String maintainerDeclaration;
  final bool compatible;
  final bool authorized;
  final String? authorizationLabel;
  final bool repositoryEnabled;
  final DateTime? lastPlayedAt;
  final String? installedVersion;
  final bool paused;
  final bool preferred;
  final bool blocked;
  final bool readOnly;
  final bool manageable;

  String get name => entry.name;
  String get version => entry.version;
  String get candidateKey => '$repositoryId::$collectionId::${entry.name}';
  String get installedKey =>
      '$repositoryId::$collectionId::${itemId ?? entry.name}';
  bool get installed =>
      installedVersion != null && installedVersion!.trim().isNotEmpty;
  bool get eligible => compatible && !blocked && repositoryEnabled;
  bool get updateAvailable => installed && installedVersion != version;
  StreamRepositoryItemRef? get itemRef => itemId == null
      ? null
      : StreamRepositoryItemRef(
          repositoryId: repositoryId,
          collectionId: collectionId,
          itemId: itemId!,
        );
  String get authorizationText =>
      authorizationLabel ?? (authorized ? '已授权' : '未授权');
}

@immutable
final class StreamRepositoryPreviewEntry {
  const StreamRepositoryPreviewEntry({
    required this.kind,
    required this.name,
    this.version,
    this.message,
    this.permissionExpansion = false,
    this.retryable = false,
    this.repositoryId,
    this.collectionId,
    this.qualifiedOverride,
  });

  final StreamRepositoryPreviewKind kind;
  final String name;
  final String? version;
  final String? message;
  final bool permissionExpansion;
  final bool retryable;
  final String? repositoryId;
  final String? collectionId;
  final bool? qualifiedOverride;

  bool get isRetryable =>
      kind == StreamRepositoryPreviewKind.failed || retryable;

  bool get qualified =>
      qualifiedOverride ??
      (kind == StreamRepositoryPreviewKind.added ||
          kind == StreamRepositoryPreviewKind.updated);
}

@immutable
final class StreamRepositoryPreview {
  StreamRepositoryPreview({
    required List<StreamRepositoryPreviewEntry> entries,
  }) : entries = List<StreamRepositoryPreviewEntry>.unmodifiable(entries);

  final List<StreamRepositoryPreviewEntry> entries;

  int countOf(StreamRepositoryPreviewKind kind) =>
      entries.where((entry) => entry.kind == kind).length;

  bool get hasPermissionExpansion =>
      entries.any((entry) => entry.permissionExpansion);

  List<StreamRepositoryPreviewEntry> get permissionExpansions =>
      <StreamRepositoryPreviewEntry>[
        for (final entry in entries)
          if (entry.permissionExpansion) entry,
      ];

  List<StreamRepositoryPreviewEntry> get excludedEntries =>
      <StreamRepositoryPreviewEntry>[
        for (final entry in entries)
          if (entry.kind == StreamRepositoryPreviewKind.excluded) entry,
      ];

  int get successCount =>
      countOf(StreamRepositoryPreviewKind.added) +
      countOf(StreamRepositoryPreviewKind.updated) +
      countOf(StreamRepositoryPreviewKind.removed);

  int get qualifiedCount => entries.where((entry) => entry.qualified).length;
}

@immutable
final class StreamRepositoryResult {
  const StreamRepositoryResult({
    required this.title,
    required this.message,
    this.added = 0,
    this.updated = 0,
    this.removed = 0,
    this.duplicate = 0,
    this.conflict = 0,
    this.failed = 0,
    this.excluded = 0,
    this.canContinue = false,
  });

  final String title;
  final String message;
  final int added;
  final int updated;
  final int removed;
  final int duplicate;
  final int conflict;
  final int failed;
  final int excluded;
  final bool canContinue;

  int get successCount => added + updated + removed;
}

@immutable
final class StreamRepositoryCandidateRef {
  const StreamRepositoryCandidateRef({
    required this.repositoryId,
    required this.collectionId,
    required this.name,
  });

  final String repositoryId;
  final String collectionId;
  final String name;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamRepositoryCandidateRef &&
          repositoryId == other.repositoryId &&
          collectionId == other.collectionId &&
          name == other.name;

  @override
  int get hashCode => Object.hash(repositoryId, collectionId, name);
}

@immutable
final class StreamRepositorySelectionRequest {
  StreamRepositorySelectionRequest({
    required List<StreamRepositoryCandidateRef> refs,
  }) : refs = List<StreamRepositoryCandidateRef>.unmodifiable(refs);

  final List<StreamRepositoryCandidateRef> refs;
}

@immutable
final class StreamRepositoryViewModel {
  StreamRepositoryViewModel({
    List<StreamRepositoryViewData> repositories =
        const <StreamRepositoryViewData>[],
    List<StreamRepositorySourceViewData> sources =
        const <StreamRepositorySourceViewData>[],
    List<StreamRepositorySourceViewData> installed =
        const <StreamRepositorySourceViewData>[],
    List<StreamRepositoryCollectionViewData> collections =
        const <StreamRepositoryCollectionViewData>[],
    this.installPreview,
    this.installResult,
    this.episodeSourceAvailable = true,
    this.networkFailure = false,
    this.sourceStateOverride,
    this.initialTab = StreamRepositoryTab.discover,
    this.isLoading = false,
    this.loadingStageLabel,
    this.actionErrorMessage,
    this.actionNoticeMessage,
  }) : repositories = List<StreamRepositoryViewData>.unmodifiable(
         repositories,
       ),
       sources = List<StreamRepositorySourceViewData>.unmodifiable(sources),
       installed = List<StreamRepositorySourceViewData>.unmodifiable(
         installed,
       ),
       collections = List<StreamRepositoryCollectionViewData>.unmodifiable(
         collections,
       );

  final List<StreamRepositoryViewData> repositories;
  final List<StreamRepositorySourceViewData> sources;
  final List<StreamRepositorySourceViewData> installed;
  final List<StreamRepositoryCollectionViewData> collections;
  final StreamRepositoryPreview? installPreview;
  final StreamRepositoryResult? installResult;
  final bool episodeSourceAvailable;
  final bool networkFailure;
  final StreamRepositorySourceState? sourceStateOverride;
  final StreamRepositoryTab initialTab;
  final bool isLoading;
  final String? loadingStageLabel;
  final String? actionErrorMessage;
  final String? actionNoticeMessage;

  StreamRepositorySourceState get sourceState {
    final override = sourceStateOverride;
    if (override != null) return override;
    if (repositories.isEmpty) {
      return StreamRepositorySourceState.noConfiguration;
    }
    if (repositories.every((repository) => !repository.enabled)) {
      return StreamRepositorySourceState.allDisabled;
    }
    if (networkFailure) return StreamRepositorySourceState.networkFailure;
    if (!episodeSourceAvailable) {
      return StreamRepositorySourceState.noEpisodeSource;
    }
    return StreamRepositorySourceState.ready;
  }
}

class StreamRepositoryView extends StatefulWidget {
  const StreamRepositoryView({
    super.key,
    required this.model,
    this.onReviewHttpsRepository,
    this.onPickDirectRuleFiles,
    this.onPasteDirectRuleText,
    this.onRefreshRepository,
    this.onToggleRepositoryEnabled,
    this.onRemoveRepository,
    this.onRollbackRepository,
    this.onPreviewSelection,
    this.onRetryInstallFailed,
    this.onConfirmInstallPreview,
    this.onCancelInstallPreview,
    this.onPauseAllInstalled,
    this.onResumeAllInstalled,
    this.onUpdateAllInstalled,
    this.onToggleCollectionPaused,
    this.onUpdateCollection,
    this.onToggleInstalledPaused,
    this.onOverrideInstalled,
    this.onMoveInstalled,
    this.onOpenShare,
    this.onExportShare,
    this.onRetryNetwork,
    this.onAddSourceAndContinue,
    this.onCancelMissingSource,
    this.onCancelLoading,
    this.onContinueResult,
    this.onDismissResult,
  });

  final StreamRepositoryViewModel model;
  final ValueChanged<String>? onReviewHttpsRepository;
  final VoidCallback? onPickDirectRuleFiles;
  final VoidCallback? onPasteDirectRuleText;
  final ValueChanged<String>? onRefreshRepository;
  final void Function(String repositoryId, bool enabled)?
  onToggleRepositoryEnabled;
  final void Function(String repositoryId, StreamRepositoryRemovalAction action)?
  onRemoveRepository;
  final ValueChanged<String>? onRollbackRepository;
  final ValueChanged<StreamRepositorySelectionRequest>? onPreviewSelection;
  final ValueChanged<StreamRepositoryPreviewEntry>? onRetryInstallFailed;
  final VoidCallback? onConfirmInstallPreview;
  final VoidCallback? onCancelInstallPreview;
  final VoidCallback? onPauseAllInstalled;
  final VoidCallback? onResumeAllInstalled;
  final VoidCallback? onUpdateAllInstalled;
  final void Function(String repositoryId, String collectionId, bool paused)?
  onToggleCollectionPaused;
  final void Function(String repositoryId, String collectionId)?
  onUpdateCollection;
  final void Function(StreamRepositoryItemRef ref, bool paused)?
  onToggleInstalledPaused;
  final ValueChanged<StreamRepositoryItemRef>? onOverrideInstalled;
  final void Function(StreamRepositoryItemRef ref, int toIndex)? onMoveInstalled;
  final VoidCallback? onOpenShare;
  final VoidCallback? onExportShare;
  final VoidCallback? onRetryNetwork;
  final VoidCallback? onAddSourceAndContinue;
  final VoidCallback? onCancelMissingSource;
  final VoidCallback? onCancelLoading;
  final VoidCallback? onContinueResult;
  final VoidCallback? onDismissResult;

  @override
  State<StreamRepositoryView> createState() => _StreamRepositoryViewState();
}

class _StreamRepositoryViewState extends State<StreamRepositoryView> {
  late StreamRepositoryTab _tab;
  final Set<String> _selected = <String>{};
  final TextEditingController _httpsController = TextEditingController();
  bool _helpExpanded = false;
  String? _httpsError;
  bool _permissionAcknowledged = false;
  String _previewSignature = '';

  @override
  void initState() {
    super.initState();
    _tab = widget.model.initialTab;
    _previewSignature = _signatureOf(widget.model);
  }

  @override
  void didUpdateWidget(covariant StreamRepositoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final eligibleKeys = _eligibleCandidates(
      widget.model,
    ).map((source) => source.candidateKey).toSet();
    _selected.removeWhere((key) => !eligibleKeys.contains(key));
    final nextSignature = _signatureOf(widget.model);
    if (nextSignature != _previewSignature) {
      _previewSignature = nextSignature;
      _permissionAcknowledged = false;
    }
  }

  @override
  void dispose() {
    _httpsController.dispose();
    super.dispose();
  }

  String _signatureOf(StreamRepositoryViewModel model) {
    final preview = model.installPreview;
    if (preview == null) return 'null';
    return preview.entries
        .map(
          (entry) =>
              '${entry.kind.name}:${entry.name}:${entry.version}:'
              '${entry.permissionExpansion}:${entry.retryable}',
        )
        .join('|');
  }

  bool _repositoryEnabled(StreamRepositoryViewModel model, String id) {
    for (final repository in model.repositories) {
      if (repository.repositoryId == id) return repository.enabled;
    }
    return true;
  }

  List<StreamRepositorySourceViewData> _eligibleCandidates(
    StreamRepositoryViewModel model,
  ) => <StreamRepositorySourceViewData>[
    for (final source in model.sources)
      if (source.eligible && _repositoryEnabled(model, source.repositoryId))
        source,
  ];

  void _toggleSelection(StreamRepositorySourceViewData source) {
    if (!source.eligible) return;
    setState(() {
      final key = source.candidateKey;
      if (!_selected.add(key)) _selected.remove(key);
    });
  }

  void _selectAllEligible() {
    setState(() {
      _selected
        ..clear()
        ..addAll(
          _eligibleCandidates(widget.model).map((source) => source.candidateKey),
        );
    });
  }

  void _clearSelection() {
    setState(_selected.clear);
  }

  void _requestPreview() {
    final refs = <StreamRepositoryCandidateRef>[];
    for (final source in _eligibleCandidates(widget.model)) {
      if (!_selected.contains(source.candidateKey)) continue;
      refs.add(
        StreamRepositoryCandidateRef(
          repositoryId: source.repositoryId,
          collectionId: source.collectionId,
          name: source.name,
        ),
      );
    }
    if (refs.isEmpty) return;
    widget.onPreviewSelection?.call(
      StreamRepositorySelectionRequest(refs: refs),
    );
  }

  void _submitHttps() {
    final text = _httpsController.text.trim();
    if (text.isEmpty) {
      setState(() {
        _httpsError = '请输入 HTTPS 仓库目录或 index.json 地址';
      });
      return;
    }
    setState(() {
      _httpsError = null;
    });
    widget.onReviewHttpsRepository?.call(text);
  }

  Future<void> _confirmRemove(StreamRepositoryViewData repository) async {
    final tokens = VelaAppearanceScope.of(context);
    final action = await showControlCenterDialog<StreamRepositoryRemovalAction>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: const Text(
          '移除来源仓库',
          style: TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '请选择如何处理仓库「${repository.displayName}」：'
          '可保留已安装来源、仅停用仓库，或同时移除仓库与已安装来源。',
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.body,
            height: 1.5,
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('repository-remove-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('repository-remove-keep'),
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(StreamRepositoryRemovalAction.keepSources),
            child: const Text('保留已安装并移除'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('repository-remove-disable'),
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(StreamRepositoryRemovalAction.disableRepository),
            child: const Text('停用仓库'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('repository-remove-all'),
            style: OutlinedButton.styleFrom(
              foregroundColor: kControlCenterDanger,
              side: const BorderSide(color: kControlCenterDanger),
            ),
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(StreamRepositoryRemovalAction.removeSources),
            child: const Text('移除仓库与已安装'),
          ),
        ],
      ),
    );
    if (action != null && mounted) {
      widget.onRemoveRepository?.call(repository.repositoryId, action);
    }
  }

  String _formatDateTime(DateTime value) {
    final month = value.month.toString().padLeft(2, '0');
    final day = value.day.toString().padLeft(2, '0');
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '${value.year}-$month-$day $hour:$minute';
  }

  List<Widget> _buildChrome(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
    StreamRepositorySourceState state, {
    required bool includeSourceBanner,
  }) => <Widget>[
    _buildHeader(tokens),
    const SizedBox(height: 12),
    _buildTabs(tokens),
    if (model.isLoading) ...<Widget>[
      const SizedBox(height: 12),
      _buildLoadingCard(tokens, model),
    ],
    if (model.actionErrorMessage != null) ...<Widget>[
      const SizedBox(height: 12),
      _feedbackBanner(
        tokens,
        model.actionErrorMessage!,
        error: true,
      ),
    ],
    if (model.actionNoticeMessage != null) ...<Widget>[
      const SizedBox(height: 12),
      _feedbackBanner(
        tokens,
        model.actionNoticeMessage!,
        error: false,
      ),
    ],
    if (includeSourceBanner && state != StreamRepositorySourceState.ready) ...<Widget>[
      const SizedBox(height: 12),
      _buildSourceStateBanner(tokens, state),
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    final state = model.sourceState;
    final preview = model.installPreview;
    final result = model.installResult;
    if (preview != null || result != null) {
      return ColoredBox(
        color: tokens.stageMaskColor,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: _buildChrome(
                  tokens,
                  model,
                  state,
                  includeSourceBanner: false,
                ),
              ),
            ),
            Expanded(
              child: preview != null
                  ? _buildPreviewStage(tokens, preview)
                  : _buildResultStage(tokens, result!),
            ),
          ],
        ),
      );
    }
    return ColoredBox(
      color: tokens.stageMaskColor,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 18, 24, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            ..._buildChrome(
              tokens,
              model,
              state,
              includeSourceBanner: true,
            ),
            const SizedBox(height: 14),
            switch (_tab) {
              StreamRepositoryTab.discover => _buildDiscoverTab(
                tokens,
                model,
                state,
              ),
              StreamRepositoryTab.installed => _buildInstalledTab(
                tokens,
                model,
              ),
              StreamRepositoryTab.manage => _buildManageTab(tokens, model),
            },
          ],
        ),
      ),
    );
  }

  Widget _buildLoadingCard(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
  ) {
    return Container(
      key: const ValueKey<String>('repository-loading'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: 16,
            height: 16,
            child: Icon(
              Icons.hourglass_top_rounded,
              size: 16,
              color: Colors.white70,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              model.loadingStageLabel ?? '正在处理来源仓库…',
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
          if (widget.onCancelLoading != null)
            TextButton(
              key: const ValueKey<String>('repository-cancel-loading'),
              onPressed: widget.onCancelLoading,
              child: const Text('取消'),
            ),
        ],
      ),
    );
  }

  Widget _feedbackBanner(
    VelaVisualTokens tokens,
    String message, {
    required bool error,
  }) {
    final color = error ? kControlCenterDanger : const Color(0xFF4ADE80);
    return Container(
      key: const ValueKey<String>('repository-feedback'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.36)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            error ? Icons.error_outline_rounded : Icons.info_outline_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(VelaVisualTokens tokens) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(
          Icons.inventory_2_outlined,
          size: 20,
          color: tokens.accentColor,
        ),
        const SizedBox(width: 8),
        const Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '播放来源仓库',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              SizedBox(height: 4),
              Text(
                '发现来源、已安装与管理仓库；不提供默认仓库或推荐，不发起外站请求。',
                style: controlCenterSecondaryText,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTabs(VelaVisualTokens tokens) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        for (final tab in StreamRepositoryTab.values)
          ChoiceChip(
            key: ValueKey<String>('repository-tab-${tab.name}'),
            label: Text(tab.label),
            selected: _tab == tab,
            chipAnimationStyle: controlCenterChipAnimation(tokens),
            selectedColor: tokens.accentColor.withValues(alpha: 0.24),
            checkmarkColor: tokens.accentColor,
            onSelected: (_) => setState(() => _tab = tab),
          ),
      ],
    );
  }

  Widget _buildSourceStateBanner(
    VelaVisualTokens tokens,
    StreamRepositorySourceState state,
  ) {
    switch (state) {
      case StreamRepositorySourceState.noConfiguration:
        return _stateBanner(
          key: const ValueKey<String>(
            'repository-source-state-noConfiguration',
          ),
          tokens: tokens,
          icon: Icons.inventory_2_outlined,
          title: '尚未配置来源仓库',
          body: '请输入 HTTPS 仓库目录或 index.json，或通过文件/粘贴直导播放来源。',
        );
      case StreamRepositorySourceState.allDisabled:
        return _stateBanner(
          key: const ValueKey<String>('repository-source-state-allDisabled'),
          tokens: tokens,
          icon: Icons.pause_circle_outline_rounded,
          title: '所有来源仓库已停用',
          body: '启用至少一个来源仓库后才能发现或更新来源。',
          actions: <Widget>[
            OutlinedButton(
              key: const ValueKey<String>('repository-open-manage'),
              onPressed: () =>
                  setState(() => _tab = StreamRepositoryTab.manage),
              child: const Text('前往管理仓库'),
            ),
          ],
        );
      case StreamRepositorySourceState.networkFailure:
        return _stateBanner(
          key: const ValueKey<String>(
            'repository-source-state-networkFailure',
          ),
          tokens: tokens,
          icon: Icons.wifi_off_rounded,
          title: '网络失败，暂时无法更新来源',
          body: '请检查网络后重试；已安装来源不受影响。',
          warning: true,
          actions: <Widget>[
            if (widget.onRetryNetwork != null)
              OutlinedButton(
                key: const ValueKey<String>('repository-retry-network'),
                onPressed: widget.onRetryNetwork,
                child: const Text('重试'),
              ),
          ],
        );
      case StreamRepositorySourceState.noEpisodeSource:
        return _stateBanner(
          key: const ValueKey<String>(
            'repository-source-state-noEpisodeSource',
          ),
          tokens: tokens,
          icon: Icons.link_off_rounded,
          title: '本集暂无可用来源',
          body: '可明确添加来源后继续播放，或取消返回；取消不会触发播放。',
          actions: <Widget>[
            FilledButton(
              key: const ValueKey<String>('repository-add-and-continue'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.accentColor,
                foregroundColor: tokens.onAccentColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: widget.onAddSourceAndContinue,
              child: const Text('添加来源并继续'),
            ),
            TextButton(
              key: const ValueKey<String>('repository-cancel-missing'),
              onPressed: widget.onCancelMissingSource,
              child: const Text('取消'),
            ),
          ],
        );
      case StreamRepositorySourceState.ready:
        return const SizedBox.shrink();
    }
  }

  Widget _stateBanner({
    required Key key,
    required VelaVisualTokens tokens,
    required IconData icon,
    required String title,
    required String body,
    List<Widget> actions = const <Widget>[],
    bool warning = false,
  }) {
    final color = warning ? kControlCenterWarning : tokens.accentColor;
    return Container(
      key: key,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.36)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.title,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            body,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.label,
              height: 1.45,
            ),
          ),
          if (actions.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: actions),
          ],
        ],
      ),
    );
  }

  Widget _buildDiscoverTab(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
    StreamRepositorySourceState state,
  ) {
    final children = <Widget>[];
    if (state == StreamRepositorySourceState.noConfiguration) {
      children.add(_buildAddRepositoryCard(tokens));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );
    }
    if (state == StreamRepositorySourceState.allDisabled) {
      children.add(
        _emptyCard(
          tokens,
          key: const ValueKey<String>('repository-discover-all-disabled'),
          text: '所有仓库已停用，启用后会在这里展示索引条目。',
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );
    }

    children.add(
      Container(
        key: const ValueKey<String>('repository-index-notice'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: const Text(
          '索引说明：按仓库冻结索引原序展示，不按热度排序；索引不代表可播放。'
          '播放来源文件位于同目录 <name>.json。',
          style: controlCenterSecondaryText,
        ),
      ),
    );
    children.add(const SizedBox(height: 10));

    final candidates = <StreamRepositorySourceViewData>[
      for (final source in model.sources)
        if (_repositoryEnabled(model, source.repositoryId)) source,
    ];
    if (candidates.isEmpty) {
      children.add(
        _emptyCard(
          tokens,
          key: const ValueKey<String>('repository-discover-empty'),
          text: '当前启用的仓库没有发现条目。',
        ),
      );
    } else {
      children.add(_buildSelectionBar(tokens, candidates));
      children.add(const SizedBox(height: 8));
      for (final source in candidates) {
        children.add(_buildCandidateCard(tokens, source));
        children.add(const SizedBox(height: 8));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildSelectionBar(
    VelaVisualTokens tokens,
    List<StreamRepositorySourceViewData> candidates,
  ) {
    final eligible = candidates.where((source) => source.eligible).toList();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Text(
          '已选 ${_selected.length} 项',
          key: const ValueKey<String>('repository-selected-count'),
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.label,
            fontWeight: FontWeight.w600,
          ),
        ),
        OutlinedButton(
          key: const ValueKey<String>('repository-select-all-eligible'),
          style: _secondaryStyle(tokens),
          onPressed: eligible.isEmpty ? null : _selectAllEligible,
          child: const Text('全选合格'),
        ),
        OutlinedButton(
          key: const ValueKey<String>('repository-clear-selection'),
          style: _secondaryStyle(tokens),
          onPressed: _selected.isEmpty ? null : _clearSelection,
          child: const Text('清空选择'),
        ),
        FilledButton(
          key: const ValueKey<String>('repository-preview-selected'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.accentColor,
            foregroundColor: tokens.onAccentColor,
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: _selected.isEmpty || widget.onPreviewSelection == null
              ? null
              : _requestPreview,
          child: const Text('预览安装/更新'),
        ),
      ],
    );
  }

  Widget _buildCandidateCard(
    VelaVisualTokens tokens,
    StreamRepositorySourceViewData source,
  ) {
    final key = source.candidateKey;
    final selected = _selected.contains(key);
    final eligibilityReason = source.blocked
        ? '已撤权或危险项，暂不可安装'
        : source.eligible
        ? null
        : !source.repositoryEnabled
        ? '仓库已停用，暂不可安装'
        : source.compatible
        ? '播放来源配置不完整，暂不可安装'
        : '不兼容，暂不可安装';
    return Container(
      key: ValueKey<String>('repository-candidate-$key'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(
          color: selected ? tokens.accentColor : tokens.hairlineBorderColor,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Checkbox(
                key: ValueKey<String>('repository-select-$key'),
                value: selected,
                activeColor: tokens.accentColor,
                onChanged: source.eligible ? (_) => _toggleSelection(source) : null,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          source.name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: VelaTypographyTokens.title,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        _tag(tokens, 'v${source.version}'),
                        _tag(
                          tokens,
                          source.installed
                              ? '已安装 ${source.installedVersion}'
                              : '未安装',
                          color: source.installed
                              ? const Color(0xFF4ADE80)
                              : Colors.white54,
                        ),
                        if (source.updateAvailable)
                          _tag(tokens, '可更新', color: tokens.accentSoftColor),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '仓库：${source.repositoryName}'
                      '${source.collectionName.isEmpty ? '' : ' · 集合：${source.collectionName}'}'
                      ' · 索引更新：${source.entry.lastUpdate ?? ''}',
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '原生播放器声明：${source.entry.useNativePlayer ? '是' : '否'} · '
                      '反爬声明：${source.entry.antiCrawlerEnabled ? '是' : '否'}',
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _buildFourColumns(
            tokens,
            prefix: 'repository',
            sourceKey: key,
            source: source,
          ),
          const SizedBox(height: 8),
          Container(
            key: ValueKey<String>('repository-rule-file-$key'),
            child: Text(
              '播放来源文件：${source.entry.name}.json',
              style: const TextStyle(
                color: Colors.white60,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ),
          if (eligibilityReason != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              eligibilityReason,
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFourColumns(
    VelaVisualTokens tokens, {
    required String prefix,
    required String sourceKey,
    required StreamRepositorySourceViewData source,
  }) {
    final declaration = source.maintainerDeclaration.trim().isEmpty
        ? '未提供声明'
        : source.maintainerDeclaration.trim();
    final author = source.entry.author?.trim();
    final authorText = author == null || author.isEmpty ? '未声明' : author;
    final recentText = source.lastPlayedAt == null
        ? '暂无实播'
        : _formatDateTime(source.lastPlayedAt!);
    return Wrap(
      spacing: 10,
      runSpacing: 8,
      children: <Widget>[
        _infoCell(
          tokens,
          key: ValueKey<String>('$prefix-maintainer-$sourceKey'),
          label: '维护者声明',
          value: '$authorText · $declaration',
          width: 240,
        ),
        _infoCell(
          tokens,
          key: ValueKey<String>('$prefix-compatible-$sourceKey'),
          label: '兼容性',
          value: source.compatible ? '兼容' : '不兼容',
          width: 120,
          color: source.compatible ? const Color(0xFF4ADE80) : kControlCenterWarning,
        ),
        _infoCell(
          tokens,
          key: ValueKey<String>('$prefix-authorized-$sourceKey'),
          label: '授权状态',
          value: source.authorizationText,
          width: 120,
          color: source.authorized ? const Color(0xFF4ADE80) : kControlCenterWarning,
        ),
        _infoCell(
          tokens,
          key: ValueKey<String>('$prefix-recent-$sourceKey'),
          label: '最近实播',
          value: recentText,
          width: 160,
          color: source.lastPlayedAt == null
              ? Colors.white54
              : tokens.accentSoftColor,
        ),
      ],
    );
  }

  Widget _infoCell(
    VelaVisualTokens tokens, {
    required Key key,
    required String label,
    required String value,
    required double width,
    Color? color,
  }) {
    return SizedBox(
      width: width,
      child: Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              label,
              style: const TextStyle(
                color: Colors.white54,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color ?? Colors.white,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInstalledTab(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
  ) {
    final items = model.installed;
    final collections = model.collections;
    final children = <Widget>[];
    if (collections.isNotEmpty) {
      children.add(const ControlCenterSectionTitle(title: '集合'));
      for (final collection in collections) {
        children.add(_buildCollectionRow(tokens, collection));
        children.add(const SizedBox(height: 8));
      }
      children.add(const SizedBox(height: 4));
    }
    if (items.isEmpty) {
      children.add(
        _emptyCard(
          tokens,
          key: const ValueKey<String>('repository-installed-empty'),
          text: '尚未安装任何来源。',
        ),
      );
    } else {
      children.add(
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            const Text(
              '集合批量',
              style: TextStyle(
                color: Colors.white70,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
            OutlinedButton(
              key: const ValueKey<String>('repository-pause-all'),
              style: _secondaryStyle(tokens),
              onPressed: widget.onPauseAllInstalled,
              child: const Text('暂停全部'),
            ),
            OutlinedButton(
              key: const ValueKey<String>('repository-resume-all'),
              style: _secondaryStyle(tokens),
              onPressed: widget.onResumeAllInstalled,
              child: const Text('恢复全部'),
            ),
            OutlinedButton(
              key: const ValueKey<String>('repository-update-all'),
              style: _secondaryStyle(tokens),
              onPressed: widget.onUpdateAllInstalled,
              child: const Text('更新全部'),
            ),
          ],
        ),
      );
      children.add(const SizedBox(height: 10));
      for (final (index, item) in items.indexed) {
        children.add(_buildInstalledItemCard(tokens, item, index, items.length));
        children.add(const SizedBox(height: 8));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildCollectionRow(
    VelaVisualTokens tokens,
    StreamRepositoryCollectionViewData collection,
  ) {
    final ref = StreamRepositoryCollectionRef(
      repositoryId: collection.repositoryId,
      collectionId: collection.collectionId,
    );
    return Container(
      key: ValueKey<String>('repository-collection-${ref.key}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: <Widget>[
                    Text(
                      collection.name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.body,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    _tag(tokens, '仓库：${collection.repositoryName}'),
                    _tag(
                      tokens,
                      collection.paused ? '已暂停' : '启用中',
                      color: collection.paused
                          ? kControlCenterWarning
                          : const Color(0xFF4ADE80),
                    ),
                    _tag(tokens, '${collection.itemCount} 项'),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            key: ValueKey<String>('repository-collection-toggle-${ref.key}'),
            style: _secondaryStyle(tokens),
            onPressed: widget.onToggleCollectionPaused == null
                ? null
                : () => widget.onToggleCollectionPaused!(
                    collection.repositoryId,
                    collection.collectionId,
                    !collection.paused,
                  ),
            child: Text(collection.paused ? '恢复集合' : '暂停集合'),
          ),
          const SizedBox(width: 6),
          OutlinedButton(
            key: ValueKey<String>('repository-collection-update-${ref.key}'),
            style: _secondaryStyle(tokens),
            onPressed: widget.onUpdateCollection == null
                ? null
                : () => widget.onUpdateCollection!(
                    collection.repositoryId,
                    collection.collectionId,
                  ),
            child: const Text('更新集合'),
          ),
        ],
      ),
    );
  }

  Widget _buildInstalledItemCard(
    VelaVisualTokens tokens,
    StreamRepositorySourceViewData item,
    int index,
    int total,
  ) {
    final key = item.installedKey;
    final ref = item.itemRef;
    final manage = item.manageable && ref != null && !item.readOnly;
    return Container(
      key: ValueKey<String>('repository-installed-$key'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text(
                item.name,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              _tag(tokens, 'v${item.version}'),
              _tag(
                tokens,
                item.repositoryName.isEmpty ? '直导' : '仓库：${item.repositoryName}',
              ),
              if (item.collectionName.isNotEmpty)
                _tag(tokens, '集合：${item.collectionName}'),
              _tag(
                tokens,
                item.paused ? '已暂停' : '启用中',
                color: item.paused
                    ? kControlCenterWarning
                    : const Color(0xFF4ADE80),
              ),
              if (item.preferred)
                _tag(tokens, '已覆盖', color: tokens.accentSoftColor),
              if (item.readOnly) _tag(tokens, '直导播放来源'),
              if (manage) _tag(tokens, '排序 ${index + 1}'),
            ],
          ),
          const SizedBox(height: 8),
          _buildFourColumns(
            tokens,
            prefix: 'repository-installed',
            sourceKey: key,
            source: item,
          ),
          if (manage) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                OutlinedButton(
                  key: ValueKey<String>('repository-installed-toggle-$key'),
                  style: _secondaryStyle(tokens),
                  onPressed: widget.onToggleInstalledPaused == null
                      ? null
                      : () => widget.onToggleInstalledPaused!(
                          ref,
                          !item.paused,
                        ),
                  child: Text(item.paused ? '恢复' : '暂停'),
                ),
                OutlinedButton(
                  key: ValueKey<String>('repository-installed-override-$key'),
                  style: _secondaryStyle(tokens),
                  onPressed: widget.onOverrideInstalled == null
                      ? null
                      : () => widget.onOverrideInstalled!(ref),
                  child: const Text('单项覆盖'),
                ),
                IconButton(
                  key: ValueKey<String>('repository-installed-up-$key'),
                  tooltip: '上移',
                  iconSize: 16,
                  visualDensity: VisualDensity.compact,
                  onPressed: index == 0 || widget.onMoveInstalled == null
                      ? null
                      : () => widget.onMoveInstalled!(ref, index - 1),
                  icon: const Icon(Icons.arrow_upward_rounded),
                ),
                IconButton(
                  key: ValueKey<String>('repository-installed-down-$key'),
                  tooltip: '下移',
                  iconSize: 16,
                  visualDensity: VisualDensity.compact,
                  onPressed:
                      index == total - 1 || widget.onMoveInstalled == null
                      ? null
                      : () => widget.onMoveInstalled!(ref, index + 1),
                  icon: const Icon(Icons.arrow_downward_rounded),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildManageTab(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
  ) {
    final children = <Widget>[];
    if (model.repositories.isEmpty) {
      children.add(
        Container(
          key: const ValueKey<String>('repository-empty-help'),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: const Text(
            '尚未配置来源仓库，可输入 HTTPS 仓库地址，或通过文件/粘贴直导播放来源。',
            style: controlCenterSecondaryText,
          ),
        ),
      );
      children.add(const SizedBox(height: 12));
    } else {
      for (final repository in model.repositories) {
        children.add(_buildRepositoryCard(tokens, repository));
        children.add(const SizedBox(height: 8));
      }
    }
    children.add(_buildAddRepositoryCard(tokens));
    children.add(const SizedBox(height: 14));
    children.add(_buildShareCard(tokens));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildRepositoryCard(
    VelaVisualTokens tokens,
    StreamRepositoryViewData repository,
  ) {
    final statusColor = switch (repository.status) {
      StreamRepositoryStatus.networkFailure => kControlCenterDanger,
      StreamRepositoryStatus.refreshing => kControlCenterWarning,
      StreamRepositoryStatus.ready => const Color(0xFF4ADE80),
      StreamRepositoryStatus.idle => Colors.white54,
    };
    final message = repository.statusMessage?.trim();
    return Container(
      key: ValueKey<String>('repository-card-${repository.repositoryId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text(
                repository.displayName,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              _tag(tokens, repository.enabled ? '启用中' : '已停用'),
              _tag(tokens, repository.status.label, color: statusColor),
              _tag(tokens, '索引 ${repository.entries.length} 项'),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '仓库标识：${repository.repositoryId}'
            '${repository.locationLabel.trim().isEmpty ? '' : ' · ${repository.locationLabel.trim()}'}',
            style: const TextStyle(
              color: Colors.white60,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          const SizedBox(height: 2),
          const Text(
            '播放来源文件：<name>.json',
            style: TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          if (message != null && message.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              message,
              style: TextStyle(
                color: repository.status == StreamRepositoryStatus.networkFailure
                    ? kControlCenterDanger
                    : Colors.white60,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton(
                key: ValueKey<String>(
                  'repository-refresh-${repository.repositoryId}',
                ),
                style: _secondaryStyle(tokens),
                onPressed:
                    repository.status == StreamRepositoryStatus.refreshing ||
                        widget.onRefreshRepository == null
                    ? null
                    : () => widget.onRefreshRepository!(repository.repositoryId),
                child: const Text('手动刷新'),
              ),
              OutlinedButton(
                key: ValueKey<String>(
                  'repository-toggle-${repository.repositoryId}',
                ),
                style: _secondaryStyle(tokens),
                onPressed: widget.onToggleRepositoryEnabled == null
                    ? null
                    : () => widget.onToggleRepositoryEnabled!(
                        repository.repositoryId,
                        !repository.enabled,
                      ),
                child: Text(repository.enabled ? '停用' : '启用'),
              ),
              if (repository.canRollback)
                OutlinedButton(
                  key: ValueKey<String>(
                    'repository-rollback-${repository.repositoryId}',
                  ),
                  style: _secondaryStyle(tokens),
                  onPressed: widget.onRollbackRepository == null
                      ? null
                      : () => widget.onRollbackRepository!(repository.repositoryId),
                  child: const Text('回滚更新'),
                ),
              OutlinedButton(
                key: ValueKey<String>(
                  'repository-remove-${repository.repositoryId}',
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: kControlCenterDanger,
                  side: BorderSide(
                    color: kControlCenterDanger.withValues(alpha: 0.45),
                  ),
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: widget.onRemoveRepository == null
                    ? null
                    : () => unawaited(_confirmRemove(repository)),
                child: const Text('移除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAddRepositoryCard(VelaVisualTokens tokens) {
    return Container(
      key: const ValueKey<String>('repository-add-card'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const ControlCenterSectionTitle(title: '添加来源仓库 / 直导播放来源'),
          const Text(
            '输入 HTTPS 仓库目录或 index.json；仅在明确确认访问范围后才会发起网络请求。'
            '也可选择播放来源文件或显式粘贴直导。不会自动读取剪贴板。',
            style: controlCenterSecondaryText,
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey<String>('repository-https-field'),
            controller: _httpsController,
            style: const TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.body,
            ),
            cursorColor: tokens.accentColor,
            decoration: InputDecoration(
              hintText: 'https://仓库域名/目录 或 /index.json',
              hintStyle: const TextStyle(
                color: Colors.white38,
                fontSize: VelaTypographyTokens.label,
              ),
              filled: true,
              fillColor: tokens.insetSurfaceColor,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 11,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                borderSide: BorderSide(color: tokens.hairlineBorderColor),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                borderSide: BorderSide(color: tokens.accentColor),
              ),
            ),
          ),
          if (_httpsError != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              _httpsError!,
              key: const ValueKey<String>('repository-https-error'),
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const ValueKey<String>('repository-https-review'),
                style: _accentOutlinedStyle(tokens),
                onPressed: widget.onReviewHttpsRepository == null
                    ? null
                    : _submitHttps,
                icon: const Icon(Icons.travel_explore_rounded, size: 16),
                label: const Text('确认范围并读取'),
              ),
              OutlinedButton.icon(
                key: const ValueKey<String>('repository-direct-pick-file'),
                style: _secondaryStyle(tokens),
                onPressed: widget.onPickDirectRuleFiles,
                icon: const Icon(Icons.folder_open_rounded, size: 16),
                label: const Text('选择播放来源文件直导'),
              ),
              OutlinedButton.icon(
                key: const ValueKey<String>('repository-direct-paste'),
                style: _secondaryStyle(tokens),
                onPressed: widget.onPasteDirectRuleText,
                icon: const Icon(Icons.content_paste_rounded, size: 16),
                label: const Text('粘贴直导'),
              ),
              TextButton(
                key: const ValueKey<String>('repository-help-toggle'),
                onPressed: () =>
                    setState(() => _helpExpanded = !_helpExpanded),
                child: Text(_helpExpanded ? '收起仓库帮助' : '查看仓库帮助'),
              ),
            ],
          ),
          if (_helpExpanded) _buildHelpPanel(tokens),
        ],
      ),
    );
  }

  Widget _buildHelpPanel(VelaVisualTokens tokens) {
    return Container(
      key: const ValueKey<String>('repository-help-panel'),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '仓库帮助',
            style: TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.label,
              fontWeight: FontWeight.w700,
            ),
          ),
          SizedBox(height: 6),
          Text(
            'K1 冻结索引为 13 项平铺 JSON 数组，字段固定为 name、version、'
            'useNativePlayer、antiCrawlerEnabled、author、lastUpdate。',
            style: controlCenterSecondaryText,
          ),
          SizedBox(height: 4),
          Text(
            '播放来源文件位于同目录：<name>.json；索引保持原序，不按热度排序，索引不代表可播放。',
            style: controlCenterSecondaryText,
          ),
          SizedBox(height: 4),
          Text(
            '不提供默认仓库或推荐，不发起外站请求，不注册系统协议；'
            '请仅使用自行确认合法的仓库与播放来源。',
            style: controlCenterSecondaryText,
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewStage(
    VelaVisualTokens tokens,
    StreamRepositoryPreview preview,
  ) {
    return KeyedSubtree(
      key: const ValueKey<String>('repository-install-preview'),
      child: Semantics(
      label: '安装预览',
      container: true,
      explicitChildNodes: true,
      child: Column(
        key: const ValueKey<String>('repository-preview-stage'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 6, 24, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  '预览 · 逐项复核并确认',
                  key: ValueKey<String>('repository-preview-stage-title'),
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.title,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                const Text(
                  '请逐项查看新增、变更、排除与失败项；确认只保存本地配置，不自动播放。',
                  style: controlCenterSecondaryText,
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: ListView(
              key: const ValueKey<String>('repository-preview-list'),
              padding: const EdgeInsets.fromLTRB(24, 4, 24, 12),
              children: <Widget>[
                for (final (index, entry) in preview.entries.indexed)
                  _buildPreviewEntryCard(
                    tokens,
                    entry,
                    index,
                    prefix: 'repository-preview',
                    retryCallback: widget.onRetryInstallFailed,
                  ),
              ],
            ),
          ),
          _buildPreviewActionBar(tokens, preview),
        ],
      ),
      ),
    );
  }

  Widget _buildPreviewActionBar(
    VelaVisualTokens tokens,
    StreamRepositoryPreview preview,
  ) {
    final requiresAck = preview.hasPermissionExpansion;
    final hasQualified = preview.qualifiedCount > 0;
    final canConfirm =
        hasQualified &&
        (!requiresAck || _permissionAcknowledged) &&
        widget.onConfirmInstallPreview != null;
    return Semantics(
      label: '预览操作条',
      container: true,
      explicitChildNodes: true,
      child: Container(
        key: const ValueKey<String>('repository-preview-action-bar'),
        padding: const EdgeInsets.fromLTRB(24, 10, 24, 14),
        decoration: BoxDecoration(
          color: tokens.surfaceColor,
          border: Border(
            top: BorderSide(color: tokens.hairlineBorderColor),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildPreviewCounts(tokens, preview),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                _tag(
                  tokens,
                  requiresAck ? '复核权限：需要确认扩大权限' : '复核权限：无需扩大权限',
                  key: const ValueKey<String>('repository-preview-recheck-status'),
                  color: requiresAck
                      ? kControlCenterWarning
                      : const Color(0xFF4ADE80),
                ),
                const Text(
                  '确认即本次唯一安装授权；不访问规则内站点，不自动播放；取消不写入。',
                  style: controlCenterSecondaryText,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              hasQualified
                  ? '本次确认将应用 ${preview.qualifiedCount} 项合格播放来源；'
                        '失败、冲突、排除、重复与下架项不会应用，可逐项查看或重试。'
                  : '当前没有可应用的合格播放来源；请重试失败项或取消，不会写入任何配置。',
              key: const ValueKey<String>('repository-preview-apply-summary'),
              style: controlCenterSecondaryText,
            ),
            if (requiresAck) ...<Widget>[
              const SizedBox(height: 6),
              _buildPermissionExpansion(tokens, preview),
            ],
            const SizedBox(height: 6),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                TextButton(
                  key: const ValueKey<String>('repository-cancel-preview'),
                  onPressed: widget.onCancelInstallPreview,
                  child: const Text('取消'),
                ),
                FilledButton(
                  key: const ValueKey<String>('repository-confirm-preview'),
                  style: FilledButton.styleFrom(
                    backgroundColor: tokens.accentColor,
                    foregroundColor: tokens.onAccentColor,
                    shape: const RoundedRectangleBorder(
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    ),
                  ),
                  onPressed: canConfirm
                      ? widget.onConfirmInstallPreview
                      : null,
                  child: const Text('确认安装/更新'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewCounts(
    VelaVisualTokens tokens,
    StreamRepositoryPreview preview,
  ) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: <Widget>[
        _tag(
          tokens,
          '合格 ${preview.qualifiedCount}',
          key: const ValueKey<String>('repository-preview-count-qualified'),
          color: preview.qualifiedCount > 0
              ? tokens.accentSoftColor
              : kControlCenterWarning,
        ),
        _tag(
          tokens,
          '成功 ${preview.successCount}',
          key: const ValueKey<String>('repository-preview-count-success'),
          color: const Color(0xFF4ADE80),
        ),
        for (final kind in StreamRepositoryPreviewKind.values)
          _tag(
            tokens,
            '${kind.label} ${preview.countOf(kind)}',
            key: ValueKey<String>('repository-preview-count-${kind.name}'),
            color: _kindColor(kind),
          ),
      ],
    );
  }

  Widget _buildPreviewEntryCard(
    VelaVisualTokens tokens,
    StreamRepositoryPreviewEntry entry,
    int index, {
    required String prefix,
    ValueChanged<StreamRepositoryPreviewEntry>? retryCallback,
  }) {
    return Container(
      key: ValueKey<String>('$prefix-entry-$index'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _tag(tokens, entry.kind.label, color: _kindColor(entry.kind)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      entry.name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.body,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (entry.version != null &&
                        entry.version!.trim().isNotEmpty)
                      Text(
                        'v${entry.version}',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    if (entry.permissionExpansion)
                      _tag(
                        tokens,
                        '权限扩大',
                        color: kControlCenterWarning,
                      ),
                    _tag(
                      tokens,
                      entry.qualified ? '本次应用' : '不应用',
                      key: ValueKey<String>('$prefix-apply-state-$index'),
                      color: entry.qualified
                          ? tokens.accentSoftColor
                          : Colors.white54,
                    ),
                  ],
                ),
                if (entry.message != null &&
                    entry.message!.trim().isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    entry.message!.trim(),
                    style: const TextStyle(
                      color: Colors.white60,
                      fontSize: VelaTypographyTokens.caption,
                      height: 1.4,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (entry.isRetryable)
            OutlinedButton(
              key: ValueKey<String>('$prefix-retry-$index'),
              style: _secondaryStyle(tokens),
              onPressed: retryCallback == null
                  ? null
                  : () => retryCallback(entry),
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  Widget _buildResultStage(
    VelaVisualTokens tokens,
    StreamRepositoryResult result,
  ) {
    return Semantics(
      label: '安装结果',
      container: true,
      explicitChildNodes: true,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
        child: Container(
          key: const ValueKey<String>('repository-result-stage'),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                result.title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(result.message, style: controlCenterSecondaryText),
              const SizedBox(height: 10),
              Container(
                key: const ValueKey<String>('repository-result-summary'),
                child: _buildResultCounts(tokens, result),
              ),
              if (result.canContinue) ...<Widget>[
                const SizedBox(height: 12),
                const Text(
                  '播放来源已保存；仅在你明确点击后继续原请求，不会自动播放。',
                  style: controlCenterSecondaryText,
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton(
                    key: const ValueKey<String>(
                      'repository-result-add-and-continue',
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: tokens.accentColor,
                      foregroundColor: tokens.onAccentColor,
                      shape: const RoundedRectangleBorder(
                        borderRadius: VelaVisualTokensFlutterX.controlRadius,
                      ),
                    ),
                    onPressed: widget.onContinueResult,
                    child: const Text('添加并继续'),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: OutlinedButton(
                  key: const ValueKey<String>('repository-result-done'),
                  style: _secondaryStyle(tokens),
                  onPressed: widget.onDismissResult,
                  child: const Text('返回播放来源'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResultCounts(
    VelaVisualTokens tokens,
    StreamRepositoryResult result,
  ) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: <Widget>[
        _tag(
          tokens,
          '成功 ${result.successCount}',
          key: const ValueKey<String>('repository-result-count-success'),
          color: const Color(0xFF4ADE80),
        ),
        _tag(
          tokens,
          '新增 ${result.added}',
          key: const ValueKey<String>('repository-result-count-added'),
          color: _kindColor(StreamRepositoryPreviewKind.added),
        ),
        _tag(
          tokens,
          '变化 ${result.updated}',
          key: const ValueKey<String>('repository-result-count-updated'),
          color: _kindColor(StreamRepositoryPreviewKind.updated),
        ),
        _tag(
          tokens,
          '下架 ${result.removed}',
          key: const ValueKey<String>('repository-result-count-removed'),
          color: _kindColor(StreamRepositoryPreviewKind.removed),
        ),
        _tag(
          tokens,
          '重复 ${result.duplicate}',
          key: const ValueKey<String>('repository-result-count-duplicate'),
          color: _kindColor(StreamRepositoryPreviewKind.duplicate),
        ),
        _tag(
          tokens,
          '冲突 ${result.conflict}',
          key: const ValueKey<String>('repository-result-count-conflict'),
          color: _kindColor(StreamRepositoryPreviewKind.conflict),
        ),
        _tag(
          tokens,
          '失败 ${result.failed}',
          key: const ValueKey<String>('repository-result-count-failed'),
          color: _kindColor(StreamRepositoryPreviewKind.failed),
        ),
        _tag(
          tokens,
          '排除 ${result.excluded}',
          key: const ValueKey<String>('repository-result-count-excluded'),
          color: _kindColor(StreamRepositoryPreviewKind.excluded),
        ),
      ],
    );
  }

  Widget _buildPermissionExpansion(
    VelaVisualTokens tokens,
    StreamRepositoryPreview preview,
  ) {
    final names = preview.permissionExpansions
        .map((entry) => entry.name)
        .join('、');
    return Container(
      key: const ValueKey<String>('repository-permission-expansion'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: kControlCenterWarning.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: kControlCenterWarning.withValues(alpha: 0.38)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const Text(
            '权限扩大明示',
            style: TextStyle(
              color: kControlCenterWarning,
              fontSize: VelaTypographyTokens.label,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '以下来源将在更新后扩大权限：$names。请确认后手动继续。',
            style: const TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.caption,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Checkbox(
                key: const ValueKey<String>('repository-permission-ack'),
                value: _permissionAcknowledged,
                activeColor: tokens.accentColor,
                onChanged: (_) => setState(
                  () => _permissionAcknowledged = !_permissionAcknowledged,
                ),
              ),
              const Expanded(
                child: Text(
                  '我已知晓并同意权限扩大',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.label,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildShareCard(VelaVisualTokens tokens) {
    return Container(
      key: const ValueKey<String>('repository-share-card'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const ControlCenterSectionTitle(title: '分享与接收'),
          const Text(
            '使用统一分享与接收面板；仅在显式点击复制、导出或确认接收时执行，不自动读取或写入剪贴板。',
            style: controlCenterSecondaryText,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              Container(
                key: const ValueKey<String>('repository-open-share'),
                child: OutlinedButton.icon(
                  key: const ValueKey<String>('repository-export-share'),
                  style: _secondaryStyle(tokens),
                  onPressed: widget.onOpenShare ?? widget.onExportShare,
                  icon: const Icon(Icons.ios_share_rounded, size: 16),
                  label: const Text('打开分享与接收'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _emptyCard(
    VelaVisualTokens tokens, {
    required Key key,
    required String text,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Text(text, style: controlCenterSecondaryText),
    );
  }

  Widget _tag(
    VelaVisualTokens tokens,
    String label, {
    Key? key,
    Color? color,
  }) {
    final effective = color ?? Colors.white70;
    return DecoratedBox(
      key: key,
      decoration: BoxDecoration(
        color: effective.withValues(alpha: 0.14),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: effective.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: effective,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Color _kindColor(StreamRepositoryPreviewKind kind) => switch (kind) {
    StreamRepositoryPreviewKind.added => const Color(0xFF4ADE80),
    StreamRepositoryPreviewKind.updated => const Color(0xFF60A5FA),
    StreamRepositoryPreviewKind.removed => kControlCenterWarning,
    StreamRepositoryPreviewKind.duplicate => Colors.white54,
    StreamRepositoryPreviewKind.conflict => kControlCenterWarning,
    StreamRepositoryPreviewKind.failed => kControlCenterDanger,
    StreamRepositoryPreviewKind.excluded => Colors.white54,
  };

  ButtonStyle _secondaryStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: Colors.white,
        side: BorderSide(color: tokens.hairlineBorderColor),
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );

  ButtonStyle _accentOutlinedStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: tokens.accentSoftColor,
        side: BorderSide(color: tokens.accentColor),
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );
}
