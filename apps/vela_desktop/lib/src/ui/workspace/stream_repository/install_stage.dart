// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import 'models.dart';
import 'view_state.dart';

mixin RepositoryInstallStage on RepositoryViewState {
  Widget buildPreviewStage(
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
                    '失败数包含正文下载、格式和编译失败。确认只保存合格项，不自动播放。',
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
        !widget.model.isLoading &&
        hasQualified &&
        (!requiresAck || repoPermissionAcknowledged) &&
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
          border: Border(top: BorderSide(color: tokens.hairlineBorderColor)),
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
                tag(
                  tokens,
                  requiresAck ? '复核权限：需要确认扩大权限' : '复核权限：无需扩大权限',
                  key: const ValueKey<String>(
                    'repository-preview-recheck-status',
                  ),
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
                  onPressed: widget.model.isLoading ? null : widget.onCancelInstallPreview,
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
                  onPressed: canConfirm ? widget.onConfirmInstallPreview : null,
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
        tag(
          tokens,
          '合格 ${preview.qualifiedCount}',
          key: const ValueKey<String>('repository-preview-count-qualified'),
          color: preview.qualifiedCount > 0
              ? tokens.accentSoftColor
              : kControlCenterWarning,
        ),
        tag(
          tokens,
          '成功 ${preview.successCount}',
          key: const ValueKey<String>('repository-preview-count-success'),
          color: const Color(0xFF4ADE80),
        ),
        for (final kind in StreamRepositoryPreviewKind.values)
          tag(
            tokens,
            '${kind.label} ${preview.summaryCount(kind)}',
            key: ValueKey<String>('repository-preview-count-${kind.name}'),
            color: kindColor(kind),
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
          tag(tokens, entry.kind.label, color: kindColor(entry.kind)),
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
                      tag(tokens, '权限扩大', color: kControlCenterWarning),
                    tag(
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
          if (!entry.qualified && entry.isRetryable)
            OutlinedButton(
              key: ValueKey<String>('$prefix-retry-$index'),
              style: secondaryStyle(tokens),
              onPressed: retryCallback == null
                  ? null
                  : () => retryCallback(entry),
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  Widget buildResultStage(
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
                  style: secondaryStyle(tokens),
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
        tag(
          tokens,
          '成功 ${result.successCount}',
          key: const ValueKey<String>('repository-result-count-success'),
          color: const Color(0xFF4ADE80),
        ),
        tag(
          tokens,
          '新增 ${result.added}',
          key: const ValueKey<String>('repository-result-count-added'),
          color: kindColor(StreamRepositoryPreviewKind.added),
        ),
        tag(
          tokens,
          '变化 ${result.updated}',
          key: const ValueKey<String>('repository-result-count-updated'),
          color: kindColor(StreamRepositoryPreviewKind.updated),
        ),
        tag(
          tokens,
          '下架 ${result.removed}',
          key: const ValueKey<String>('repository-result-count-removed'),
          color: kindColor(StreamRepositoryPreviewKind.removed),
        ),
        tag(
          tokens,
          '重复 ${result.duplicate}',
          key: const ValueKey<String>('repository-result-count-duplicate'),
          color: kindColor(StreamRepositoryPreviewKind.duplicate),
        ),
        tag(
          tokens,
          '冲突 ${result.conflict}',
          key: const ValueKey<String>('repository-result-count-conflict'),
          color: kindColor(StreamRepositoryPreviewKind.conflict),
        ),
        tag(
          tokens,
          '失败 ${result.failed}',
          key: const ValueKey<String>('repository-result-count-failed'),
          color: kindColor(StreamRepositoryPreviewKind.failed),
        ),
        tag(
          tokens,
          '排除 ${result.excluded}',
          key: const ValueKey<String>('repository-result-count-excluded'),
          color: kindColor(StreamRepositoryPreviewKind.excluded),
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
        border: Border.all(
          color: kControlCenterWarning.withValues(alpha: 0.38),
        ),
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
                value: repoPermissionAcknowledged,
                activeColor: tokens.accentColor,
                onChanged: (_) => setState(
                  () =>
                      repoPermissionAcknowledged = !repoPermissionAcknowledged,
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
}
