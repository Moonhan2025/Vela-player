import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import 'models.dart';
import 'view_state.dart';

mixin RepositoryManageTab on RepositoryViewState {
  Widget buildManageTab(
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
          child: Text(
            '尚未配置来源仓库，可输入 HTTPS 仓库地址，或通过文件/粘贴直导播放来源。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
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
    if (widget.healthPanel != null) children.add(widget.healthPanel!);
    children.add(buildAddRepositoryCard(tokens));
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
      StreamRepositoryStatus.ready => Color(VelaAccentPalette.emeraldMint.primaryArgb),
      StreamRepositoryStatus.idle => tokens.textMutedColor,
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
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              tag(tokens, repository.enabled ? '启用中' : '已停用'),
              tag(tokens, repository.status.label, color: statusColor),
              tag(tokens, '已安装 ${repository.entries.length} 项'),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '仓库标识：${repository.repositoryId}'
            '${repository.locationLabel.trim().isEmpty ? '' : ' · ${repository.locationLabel.trim()}'}',
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '播放来源文件：<name>.json',
            style: TextStyle(
              color: tokens.textMutedColor,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          if (message != null && message.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              message,
              style: TextStyle(
                color:
                    repository.status == StreamRepositoryStatus.networkFailure
                    ? tokens.statusFg(tokens.dangerColor)
                    : tokens.textSecondaryColor,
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
                style: secondaryStyle(tokens),
                onPressed:
                    repository.status == StreamRepositoryStatus.refreshing ||
                        widget.onRefreshRepository == null
                    ? null
                    : () =>
                          widget.onRefreshRepository!(repository.repositoryId),
                child: const Text('手动刷新'),
              ),
              if (widget.onEditSubscription != null &&
                  repository.locationLabel.startsWith('https://'))
                TextButton(
                  onPressed: () =>
                      widget.onEditSubscription!(repository.repositoryId),
                  child: const Text('编辑订阅'),
                ),
              OutlinedButton(
                key: ValueKey<String>(
                  'repository-toggle-${repository.repositoryId}',
                ),
                style: secondaryStyle(tokens),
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
                  style: secondaryStyle(tokens),
                  onPressed: widget.onRollbackRepository == null
                      ? null
                      : () => widget.onRollbackRepository!(
                          repository.repositoryId,
                        ),
                  child: const Text('回滚更新'),
                ),
              OutlinedButton(
                key: ValueKey<String>(
                  'repository-remove-${repository.repositoryId}',
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.statusFg(tokens.dangerColor),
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
                    : () => unawaited(confirmRemove(repository)),
                child: const Text('移除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget buildAddRepositoryCard(VelaVisualTokens tokens) {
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
          Text(
            '输入 HTTPS 仓库目录、索引或单站 .json；仅在明确确认访问范围后才会发起网络请求。'
            '也可选择播放来源文件或显式粘贴直导。不会自动读取剪贴板。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey<String>('repository-https-field'),
            controller: repoHttpsController,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.body,
            ),
            cursorColor: tokens.accentColor,
            decoration: InputDecoration(
              hintText: 'HTTPS 目录或 .json 文件地址',
              hintStyle: TextStyle(
                color: tokens.textMutedColor,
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
          if (repoHttpsError != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              repoHttpsError!,
              key: const ValueKey<String>('repository-https-error'),
              style: TextStyle(
                color: tokens.statusFg(kControlCenterWarning),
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
                style: accentOutlinedStyle(tokens),
                onPressed: widget.onReviewHttpsRepository == null
                    ? null
                    : submitHttps,
                icon: const Icon(Icons.travel_explore_rounded, size: 16),
                label: const Text('确认范围并读取'),
              ),
              if (widget.onSubscribe != null)
                FilledButton(
                  onPressed: () =>
                      widget.onSubscribe!(repoHttpsController.text),
                  child: const Text('添加订阅'),
                ),
              OutlinedButton.icon(
                key: const ValueKey<String>('repository-direct-pick-file'),
                style: secondaryStyle(tokens),
                onPressed: widget.onPickDirectRuleFiles,
                icon: const Icon(Icons.folder_open_rounded, size: 16),
                label: const Text('选择播放来源文件直导'),
              ),
              OutlinedButton.icon(
                key: const ValueKey<String>('repository-direct-paste'),
                style: secondaryStyle(tokens),
                onPressed: widget.onPasteDirectRuleText,
                icon: const Icon(Icons.content_paste_rounded, size: 16),
                label: const Text('粘贴直导'),
              ),
              TextButton(
                key: const ValueKey<String>('repository-help-toggle'),
                onPressed: () =>
                    setState(() => repoHelpExpanded = !repoHelpExpanded),
                child: Text(repoHelpExpanded ? '收起仓库帮助' : '查看仓库帮助'),
              ),
            ],
          ),
          if (repoHelpExpanded) _buildHelpPanel(tokens),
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '仓库帮助',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.label,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '订阅后会自动检查更新。仅想查看内容时，请选择“确认范围并读取”。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
          ),
          const SizedBox(height: 4),
          Text(
            '播放来源文件位于同目录：<name>.json；索引保持原序，不按热度排序，索引不代表可播放。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
          ),
          const SizedBox(height: 4),
          Text(
            '不提供默认仓库或推荐。只有主动测活时才会请求站点首页。'
            '请仅使用自行确认合法的仓库与播放来源。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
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
          Text(
            '使用统一分享与接收面板；仅在显式点击复制、导出或确认接收时执行，不自动读取或写入剪贴板。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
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
                  style: secondaryStyle(tokens),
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
}
