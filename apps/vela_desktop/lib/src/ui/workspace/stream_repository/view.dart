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
  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    final state = model.sourceState;
    final preview = model.installPreview;
    final result = model.installResult;
    final message = model.actionErrorMessage ?? model.actionNoticeMessage;
    final stage = preview != null || result != null;
    final body = stage
        ? _review(tokens, model)
        : SingleChildScrollView(
            key: ValueKey(repoTab),
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(tokens),
                const SizedBox(height: 14),
                if (state != StreamRepositorySourceState.ready &&
                    !(repoTab == StreamRepositoryTab.manage &&
                        state == StreamRepositorySourceState.noConfiguration)) ...[
                  _buildSourceStateBanner(tokens, state),
                  const SizedBox(height: 12),
                ],
                switch (repoTab) {
                  StreamRepositoryTab.discover => buildDiscoverTab(tokens, model, state),
                  StreamRepositoryTab.installed => buildInstalledTab(tokens, model),
                  StreamRepositoryTab.manage => buildManageTab(tokens, model),
                },
              ],
            ),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.onTabChanged == null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: _buildTabs(tokens),
          ),
        if (model.isLoading || message != null)
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: (MediaQuery.sizeOf(context).height * .22).clamp(72.0, 144.0).toDouble(),
            ),
            child: SingleChildScrollView(
              primary: false,
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              child: Semantics(
                liveRegion: true,
                child: Column(
                  children: [
                    if (model.isLoading) _buildLoadingCard(tokens, model),
                    if (message != null)
                      _feedbackBanner(
                        tokens,
                        message,
                        error: model.actionErrorMessage != null,
                      ),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: ExcludeFocus(
            excluding: model.isLoading,
            child: IgnorePointer(ignoring: model.isLoading, child: body),
          ),
        ),
      ],
    );
  }

  // Keep review actions pinned when they fit. A short or zoomed viewport
  // needs an outer scroll range as well as the independent entry list.
  Widget _review(VelaVisualTokens tokens, StreamRepositoryViewModel model) {
    final preview = model.installPreview;
    if (preview == null) return buildResultStage(tokens, model.installResult!);
    final stage = buildPreviewStage(tokens, preview);
    return LayoutBuilder(
      builder: (context, box) {
        final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
        final narrow = box.maxWidth < 540 * scale;
        final height = (narrow ? 780.0 : 390.0) * scale;
        if (box.maxHeight >= height) return stage;
        return SingleChildScrollView(
          primary: false,
          child: SizedBox(height: height, child: stage),
        );
      },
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
    final model = widget.model;
    final (title, hint) = switch (repoTab) {
      StreamRepositoryTab.discover => (
        '发现来源 · ${model.sources.where((s) => s.repositoryEnabled).length} 项',
        '从仓库索引中选择来源，预览变更后再安装。',
      ),
      StreamRepositoryTab.installed => (
        '已安装 · ${model.installed.length} 项',
        '按集合暂停、更新或排序。直导来源请在「本地规则」中管理。',
      ),
      StreamRepositoryTab.manage => (
        '管理仓库 · ${model.repositories.length} 个',
        '导入单个来源，或订阅仓库并跟踪更新。',
      ),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              title,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.display,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (TickerMode.valuesOf(context).enabled)
              ValueListenableBuilder(
                valueListenable: VelaNetworkSettingsStore.instance.listenable,
                builder: (_, settings, _) => tag(tokens, switch (settings.streamRuleRoute) {
                  VelaProxyMode.direct => '片源默认直连',
                  VelaProxyMode.system => '片源默认跟随系统网络设置',
                  VelaProxyMode.custom => '片源默认使用自定义代理',
                }),
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          hint,
          style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
        ),
      ],
    );
  }

  Widget _buildTabs(VelaVisualTokens tokens) {
    return Theme(data: Theme.of(context).copyWith(canvasColor: Colors.transparent), child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        for (final tab in StreamRepositoryTab.values)
          ChoiceChip(
            key: ValueKey<String>('repository-tab-${tab.name}'),
            label: Text(tab.label),
            showCheckmark: false, side: BorderSide.none,
            color: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? tokens.controlActiveFillColor : tokens.controlFillColor),
            surfaceTintColor: Colors.transparent, elevation: 0, pressElevation: 0,
            selectedColor: tokens.controlActiveFillColor,
            backgroundColor: tokens.controlFillColor,
            labelStyle: TextStyle(
              color: repoTab == tab ? (tokens.isLight ? tokens.accentTextColor : tokens.focusRingColor) : tokens.textSecondaryColor,
            ),
            selected: repoTab == tab,
            chipAnimationStyle: controlCenterChipAnimation(tokens),
            onSelected: (_) => selectRepositoryTab(tab),
          ),
      ],
    ));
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
          body: repoTab == StreamRepositoryTab.installed
              ? '前往「发现来源」，选择文件、粘贴规则或读取仓库索引。'
              : '没有仓库地址也可通过文件或粘贴导入播放来源。',
          actions: [
            if (repoTab == StreamRepositoryTab.installed)
              TextButton(
                key: const ValueKey('repository-empty-discover'),
                onPressed: () => selectRepositoryTab(StreamRepositoryTab.discover),
                child: const Text('前往发现来源'),
              ),
          ],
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
                onPressed: widget.model.isLoading ? null : widget.onRetryNetwork,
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
          body: '保存后可返回原集。只有在结果页点击「添加并继续」才会继续播放。',
          actions: <Widget>[
            FilledButton(
              key: const ValueKey<String>('repository-add-and-continue'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.actionAccentColor,
                foregroundColor: tokens.onActionAccentColor,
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
