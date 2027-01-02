// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../../app/stream_play/management_index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore, StreamSourceNetworkRoute;
import 'models.dart';
import 'order_buttons.dart';
import 'view_state.dart';
import 'manage_tab.dart';

String sourceAvailabilityLabel(StreamSourceAvailability value) => switch (value) {
  .available => '可用',
  .manualVerificationRequired => '需手动验证',
  .siteBlocked => '站点拦截（403）',
  .unreachable => '域名不可达',
  .playbackError => '播放异常',
  .deprecated => '已停用',
};

mixin RepositorySourceTabs on RepositoryViewState, RepositoryManageTab {
  Widget buildDiscoverTab(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
    StreamRepositorySourceState state,
  ) {
    final children = <Widget>[];
    if (state == StreamRepositorySourceState.noConfiguration) {
      return buildAddRepositoryCard(tokens);
    }
    if (state == StreamRepositorySourceState.allDisabled) {
      return emptyCard(
        tokens,
        key: const ValueKey<String>('repository-discover-all-disabled'),
        text: '所有仓库已停用，启用后会在这里展示索引条目。',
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
        child: Text(
          '索引说明：按仓库冻结索引原序展示，不按热度排序；索引不代表可播放。'
          '播放来源文件位于同目录 <name>.json。',
          style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
        ),
      ),
    );
    children.add(const SizedBox(height: 10));

    final candidates = <StreamRepositorySourceViewData>[
      for (final source in model.sources)
        if (isRepositoryEnabled(model, source.repositoryId)) source,
    ];
    if (candidates.isEmpty) {
      children.add(
        emptyCard(
          tokens,
          key: const ValueKey<String>('repository-discover-empty'),
          text: '当前没有索引条目。可在「管理仓库」中添加或刷新仓库。',
        ),
      );
      children.add(Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          key: const ValueKey('repository-discover-manage'),
          onPressed: () => selectRepositoryTab(StreamRepositoryTab.manage),
          child: const Text('前往管理仓库'),
        ),
      ));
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
          '已选 ${repoSelected.length} 项',
          key: const ValueKey<String>('repository-selected-count'),
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.label,
            fontWeight: FontWeight.w600,
          ),
        ),
        OutlinedButton(
          key: const ValueKey<String>('repository-select-all-eligible'),
          style: secondaryStyle(tokens),
          onPressed: eligible.isEmpty ? null : selectAllEligible,
          child: const Text('全选合格'),
        ),
        OutlinedButton(
          key: const ValueKey<String>('repository-clear-selection'),
          style: secondaryStyle(tokens),
          onPressed: repoSelected.isEmpty ? null : clearSelection,
          child: const Text('清空选择'),
        ),
        FilledButton(
          key: const ValueKey<String>('repository-preview-selected'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.actionAccentColor,
            foregroundColor: tokens.onActionAccentColor,
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: repoSelected.isEmpty || widget.onPreviewSelection == null
              ? null
              : requestPreview,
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
    final selected = repoSelected.contains(key);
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
        color: selected ? tokens.controlActiveFillColor : tokens.cardSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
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
                checkColor: tokens.onAccentColor,
                onChanged: source.eligible ? (_) => toggleSelection(source) : null,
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
                          style: TextStyle(
                            color: tokens.textPrimaryColor,
                            fontSize: VelaTypographyTokens.title,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        tag(tokens, 'v${source.version}'),
                        tag(
                          tokens,
                          source.installed
                              ? '已安装 ${source.installedVersion}'
                              : '未安装',
                          color: source.installed
                              ? Color(VelaAccentPalette.emeraldMint.primaryArgb)
                              : tokens.textMutedColor,
                        ),
                        if (source.updateAvailable)
                          tag(tokens, '可更新', color: tokens.focusRingColor),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '仓库：${source.repositoryName}'
                      '${source.collectionName.isEmpty ? '' : ' · 集合：${source.collectionName}'}'
                      ' · 索引更新：${source.entry.lastUpdate ?? ''}'
                      '\n${ownerLabel(source)}',
                      style: TextStyle(
                        color: tokens.textSecondaryColor,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '原生播放器声明：${source.entry.useNativePlayer ? '是' : '否'} · '
                      '反爬声明：${source.entry.antiCrawlerEnabled ? '是' : '否'}',
                      style: TextStyle(
                        color: tokens.textMutedColor,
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
              style: TextStyle(
                color: tokens.textSecondaryColor,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ),
          if (eligibilityReason != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              eligibilityReason,
              style: TextStyle(
                color: tokens.statusFg(kControlCenterWarning),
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
        : formatDateTime(source.lastPlayedAt!);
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
          color: source.compatible
              ? Color(VelaAccentPalette.emeraldMint.primaryArgb)
              : kControlCenterWarning,
        ),
        _infoCell(
          tokens,
          key: ValueKey<String>('$prefix-authorized-$sourceKey'),
          label: '授权状态',
          value: source.authorizationText,
          width: 120,
          color: source.authorized
              ? Color(VelaAccentPalette.emeraldMint.primaryArgb)
              : kControlCenterWarning,
        ),
        _infoCell(
          tokens,
          key: ValueKey<String>('$prefix-recent-$sourceKey'),
          label: '最近实播',
          value: recentText,
          width: 160,
          color: source.lastPlayedAt == null
              ? tokens.textMutedColor
              : tokens.focusRingColor,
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
              style: TextStyle(
                color: tokens.textMutedColor,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color == null ? tokens.textPrimaryColor : tokens.statusFg(color),
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget buildInstalledTab(
    VelaVisualTokens tokens,
    StreamRepositoryViewModel model,
  ) {
    final items = model.installed;
    final collections = model.collections;
    final children = <Widget>[];
    if (widget.installedHealthPanel != null) {
      children.add(widget.installedHealthPanel!);
    }
    if (items.isEmpty) {
      children.add(
        emptyCard(
          tokens,
          key: const ValueKey<String>('repository-installed-empty'),
          text: '尚未安装任何来源。',
        ),
      );
    } else if (collections.isNotEmpty) {
      children.add(
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Text(
              '集合批量',
              style: TextStyle(
                color: tokens.textSecondaryColor,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
            OutlinedButton(
              key: const ValueKey<String>('repository-pause-all'),
              style: secondaryStyle(tokens),
              onPressed: widget.onPauseAllInstalled,
              child: const Text('暂停全部'),
            ),
            OutlinedButton(
              key: const ValueKey<String>('repository-resume-all'),
              style: secondaryStyle(tokens),
              onPressed: widget.onResumeAllInstalled,
              child: const Text('恢复全部'),
            ),
            OutlinedButton(
              key: const ValueKey<String>('repository-update-all'),
              style: secondaryStyle(tokens),
              onPressed: widget.onUpdateAllInstalled,
              child: const Text('更新全部'),
            ),
          ],
        ),
      );
      children.add(const SizedBox(height: 10));
    }
    if (collections.isNotEmpty) {
      children.add(const ControlCenterSectionTitle(title: '集合'));
      for (final collection in collections) {
        children.add(_buildCollectionRow(tokens, collection));
        children.add(const SizedBox(height: 8));
      }
      children.add(const SizedBox(height: 4));
    }
    if (items.isNotEmpty) {
      final groups = {
        for (final group in collections)
          (group.repositoryId, group.collectionId): group,
      };
      for (final item in items) {
        final group = groups[(item.repositoryId, item.collectionId)];
        children.add(_buildInstalledItemCard(tokens, item, group));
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
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Text(
            collection.name,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w700,
            ),
          ),
          tag(tokens, '仓库：${collection.repositoryName} · ${collection.repositoryId}'),
          tag(tokens, '${collection.itemCount} 项'),
          tag(
            tokens,
            !collection.enabled ? '仓库已停用' : collection.paused ? '已暂停' : '启用中',
            color: !collection.enabled || collection.paused
                ? kControlCenterWarning
                : Color(VelaAccentPalette.emeraldMint.primaryArgb),
          ),
          OutlinedButton(
            key: ValueKey<String>('repository-collection-toggle-${ref.key}'),
            style: secondaryStyle(tokens),
            onPressed: widget.onToggleCollectionPaused == null
                ? null
                : () => widget.onToggleCollectionPaused!(
                    collection.repositoryId,
                    collection.collectionId,
                    !collection.paused,
                  ),
            child: Text(collection.paused ? '恢复集合' : '暂停集合'),
          ),
          OutlinedButton(
            key: ValueKey<String>('repository-collection-update-${ref.key}'),
            style: secondaryStyle(tokens),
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
    StreamRepositoryCollectionViewData? group,
  ) {
    final total = group?.itemCount ?? 0;
    final index = item.entry.sourceOrder;
    final statusLabel = installedStatus(item, group);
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
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              tag(tokens, 'v${item.version}'),
              if (item.duplicateHost) tag(tokens, '同一站点有多个来源'),
              if (item.deprecated) tag(tokens, '上游已停用'),
              if (item.rule case final rule?)
                ValueListenableBuilder(
                  valueListenable: VelaNetworkSettingsStore.instance.listenable,
                  builder: (context, settings, _) {
                    final session = streamRuleStatus(rule);
                    final label = item.healthLabel ?? '';
                    final code = session.restriction ??
                        (label.contains('403') ? 'site_blocked' :
                        label.startsWith('受限') ? 'challenge_detected' :
                        label.startsWith('失效') ? 'unreachable' : null);
                    final status = StreamSourceAvailability.classify(
                      upstreamDeprecated: item.deprecated || item.paused,
                      diagnosticCode: session.verified ? null : code);
                    return Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      if (code != null || label.isNotEmpty || item.paused || item.deprecated)
                        tag(tokens, sourceAvailabilityLabel(status)),
                      TextButton(
                        onPressed: rule.baseUri?.scheme != 'https' ? null : () async {
                          final success = await verifyStreamRule(rule);
                          if (!mounted) return;
                          setState(() {});
                          if (context.mounted && !success) {
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                              const SnackBar(content: Text('验证未完成，请检查网络后重试')));
                          }
                        },
                        child: Text(session.verified ? '手动验证（本次有效）' : '手动验证')),
                      DropdownButton<StreamSourceNetworkRoute>(
                        value: settings.routeForRule(session.id),
                        dropdownColor: tokens.elevatedSurfaceColor,
                        style: TextStyle(
                          color: tokens.textPrimaryColor,
                          fontSize: VelaTypographyTokens.body,
                        ),
                        iconEnabledColor: tokens.textSecondaryColor,
                        items: const [
                          DropdownMenuItem(value: StreamSourceNetworkRoute.followGlobal, child: Text('跟随全局')),
                          DropdownMenuItem(value: StreamSourceNetworkRoute.direct, child: Text('强制直连')),
                          DropdownMenuItem(value: StreamSourceNetworkRoute.proxy, child: Text('走代理')),
                        ],
                        onChanged: (next) async {
                          if (next == null) return;
                          final store = VelaNetworkSettingsStore.instance;
                          await store.mutate((current) {
                            final routes = {...current.streamSourceRoutes, session.id: next};
                            if (next == StreamSourceNetworkRoute.followGlobal) routes.remove(session.id);
                            return current.copyWith(streamSourceRoutes: routes);
                          });
                          invalidateStreamRule(session.id);
                        }),
                    ]);
                  },
                ),
              if (item.healthLabel case final label?)
                tag(tokens, label, key: ValueKey('repository-health-$key')),
              if (!item.readOnly) tag(tokens, '仓库：${item.repositoryName}'),
              if (!item.readOnly && item.collectionName.isNotEmpty)
                tag(tokens, '集合：${item.collectionName}'),
              tag(
                tokens,
                statusLabel,
                color: item.paused || item.blocked || !item.repositoryEnabled ||
                    group?.paused == true || group?.enabled == false
                    ? kControlCenterWarning
                    : Color(VelaAccentPalette.emeraldMint.primaryArgb),
              ),
              if (item.preferred)
                tag(tokens, '已覆盖', color: tokens.focusRingColor),

              if (manage && total > 0) tag(tokens, '集合排序 ${index + 1}/$total'),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            ownerLabel(item),
            key: ValueKey('repository-installed-owner-$key'),
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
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
                  style: secondaryStyle(tokens),
                  onPressed: widget.onToggleInstalledPaused == null ||
                      item.blocked || !item.repositoryEnabled ||
                      group?.paused == true || group?.enabled == false
                      ? null
                      : () =>
                            widget.onToggleInstalledPaused!(ref, !item.paused),
                  child: Text(item.paused ? '恢复' : '暂停'),
                ),
                OutlinedButton(
                  key: ValueKey<String>('repository-installed-override-$key'),
                  style: secondaryStyle(tokens),
                  onPressed: widget.onOverrideInstalled == null || item.blocked
                      ? null
                      : () => widget.onOverrideInstalled!(ref),
                  child: const Text('单项覆盖'),
                ),
                ...ruleOrderButtons(
                  prefix: 'repository-installed',
                  id: key,
                  index: index,
                  first: 0,
                  last: total - 1,
                  style: secondaryStyle(tokens),
                  onMove: widget.onMoveInstalled == null
                      ? null
                      : (target) => widget.onMoveInstalled!(ref, target),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
