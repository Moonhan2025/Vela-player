// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore, VelaProxyMode;
import 'models.dart';
import 'view_state.dart';
import 'manage_tab.dart';
import 'source_tabs.dart';
import 'install_stage.dart';

class StreamRepositoryView extends StatefulWidget {
  const StreamRepositoryView({
    super.key,
    required this.model,
    this.onReviewHttpsRepository,
    this.onSubscribe,
    this.onEditSubscription,
    this.onTabChanged,
    this.installedHealthPanel,
    this.healthPanel,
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
  final ValueChanged<String>? onSubscribe;
  final ValueChanged<String>? onEditSubscription;
  final ValueChanged<StreamRepositoryTab>? onTabChanged;
  final Widget? installedHealthPanel;
  final Widget? healthPanel;
  final VoidCallback? onPickDirectRuleFiles;
  final VoidCallback? onPasteDirectRuleText;
  final ValueChanged<String>? onRefreshRepository;
  final void Function(String repositoryId, bool enabled)?
  onToggleRepositoryEnabled;
  final void Function(
    String repositoryId,
    StreamRepositoryRemovalAction action,
  )?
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
  final void Function(StreamRepositoryItemRef ref, int toIndex)?
  onMoveInstalled;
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

class _StreamRepositoryViewState extends RepositoryViewState
    with RepositoryManageTab, RepositorySourceTabs, RepositoryInstallStage {
  List<Widget> _buildChrome(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
    StreamRepositorySourceState state, {
    required bool includeSourceBanner,
  }) => <Widget>[
    _buildHeader(tokens),
    if (TickerMode.valuesOf(context).enabled)
      ValueListenableBuilder(
        valueListenable: VelaNetworkSettingsStore.instance.listenable,
        builder: (_, settings, _) => Text(switch (settings.streamRuleRoute) {
          VelaProxyMode.direct => '片源默认直连',
          VelaProxyMode.system => '片源默认跟随系统网络设置',
          VelaProxyMode.custom => '片源默认使用自定义代理',
        }, style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
      ),
    const SizedBox(height: 12),
    if (widget.onTabChanged == null) _buildTabs(tokens),
    if (model.isLoading) ...<Widget>[
      const SizedBox(height: 12),
      _buildLoadingCard(tokens, model),
    ],
    if (model.actionErrorMessage != null) ...<Widget>[
      const SizedBox(height: 12),
      _feedbackBanner(tokens, model.actionErrorMessage!, error: true),
    ],
    if (model.actionErrorMessage == null &&
        model.actionNoticeMessage != null) ...<Widget>[
      const SizedBox(height: 12),
      _feedbackBanner(tokens, model.actionNoticeMessage!, error: false),
    ],
    if (includeSourceBanner &&
        state != StreamRepositorySourceState.ready) ...<Widget>[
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
                  ? buildPreviewStage(tokens, preview)
                  : buildResultStage(tokens, result!),
            ),
          ],
        ),
      );
    }
    return ColoredBox(
      color: tokens.stageMaskColor,
      child: SingleChildScrollView(
        key: ValueKey(repoTab),
        padding: const EdgeInsets.fromLTRB(24, 18, 24, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            ..._buildChrome(tokens, model, state, includeSourceBanner: true),
            const SizedBox(height: 14),
            switch (repoTab) {
              StreamRepositoryTab.discover => buildDiscoverTab(
                tokens,
                model,
                state,
              ),
              StreamRepositoryTab.installed => buildInstalledTab(tokens, model),
              StreamRepositoryTab.manage => buildManageTab(tokens, model),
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
          SizedBox(
            width: 16,
            height: 16,
            child: Icon(
              Icons.hourglass_top_rounded,
              size: 16,
              color: tokens.textSecondaryColor,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              model.loadingStageLabel ?? '正在处理来源仓库…',
              style: TextStyle(
                color: tokens.textPrimaryColor,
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
    final status = tokens.statusColors(error ? tokens.dangerColor : Color(VelaAccentPalette.emeraldMint.primaryArgb));
    return Container(
      key: const ValueKey<String>('repository-feedback'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: status.bg,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: status.border),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            error ? Icons.error_outline_rounded : Icons.info_outline_rounded,
            size: 16,
            color: status.fg,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: tokens.textPrimaryColor,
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
        Icon(Icons.inventory_2_outlined, size: 20, color: tokens.accentColor),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '播放来源仓库',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              SizedBox(height: 4),
              Text(
                '发现来源、已安装与管理仓库；不提供默认仓库或推荐，不发起外站请求。',
                style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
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
            selected: repoTab == tab,
            chipAnimationStyle: controlCenterChipAnimation(tokens),
            selectedColor: tokens.accentColor.withValues(alpha: 0.24),
            checkmarkColor: tokens.focusRingColor,
            labelStyle: TextStyle(color: tokens.textPrimaryColor),
            backgroundColor: tokens.cardSurfaceColor,
            onSelected: (_) => selectRepositoryTab(tab),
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
          body: '请输入 HTTPS 仓库目录、索引或单站 .json，或通过文件/粘贴直导播放来源。',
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
              onPressed: () => selectRepositoryTab(StreamRepositoryTab.manage),
              child: const Text('前往管理仓库'),
            ),
          ],
        );
      case StreamRepositorySourceState.networkFailure:
        return _stateBanner(
          key: const ValueKey<String>('repository-source-state-networkFailure'),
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
    final status = tokens.statusColors(warning ? kControlCenterWarning : tokens.accentColor);
    return Container(
      key: key,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: status.bg,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: status.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(icon, size: 18, color: status.fg),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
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
            style: TextStyle(
              color: tokens.textSecondaryColor,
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
}
