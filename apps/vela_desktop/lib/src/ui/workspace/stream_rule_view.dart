import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'stream_repository/order_buttons.dart';
import 'stream_rule_diagnostic.dart';

enum StreamRuleImportDisposition {
  added('新增'),
  duplicate('重复'),
  conflict('冲突'),
  invalid('无效'),
  unsupported('不支持');

  const StreamRuleImportDisposition(this.label);
  final String label;
}

@immutable
class StreamRuleImportPreviewEntry {
  const StreamRuleImportPreviewEntry({
    required this.disposition,
    this.name,
    this.ruleId,
    this.versionLabel,
    this.message,
    this.compatible = true,
  });

  final StreamRuleImportDisposition disposition;
  final String? name;
  final String? ruleId;
  final String? versionLabel;
  final String? message;
  final bool compatible;
}

@immutable
class StreamRuleImportPreview {
  StreamRuleImportPreview({
    required List<StreamRuleImportPreviewEntry> entries,
  }) : entries = List.unmodifiable(entries);

  final List<StreamRuleImportPreviewEntry> entries;

  int countOf(StreamRuleImportDisposition disposition) =>
      entries.where((entry) => entry.disposition == disposition).length;

  int get addedCount => countOf(StreamRuleImportDisposition.added);
  int get duplicateCount => countOf(StreamRuleImportDisposition.duplicate);
  int get conflictCount => countOf(StreamRuleImportDisposition.conflict);
  int get invalidCount => countOf(StreamRuleImportDisposition.invalid);
  int get unsupportedCount =>
      countOf(StreamRuleImportDisposition.unsupported);
  int get actionableCount => addedCount + conflictCount;
  bool get hasActionableEntries => actionableCount > 0;
}

@immutable
class StreamRuleEntryViewData {
  const StreamRuleEntryViewData({
    required this.ruleId,
    required this.name,
    this.versionLabel,
    this.imported = true,
    this.compatible = true,
    this.enabled = false,
    this.lastPlayedAt,
    this.canRollback = false,
    this.orderGroup,
  });

  final String ruleId;
  final String name;
  final String? versionLabel;
  final bool imported;
  final bool compatible;
  final bool enabled;
  final DateTime? lastPlayedAt;
  final bool canRollback;
  final (String, String)? orderGroup;
}

@immutable
class StreamRuleManagerViewModel {
  StreamRuleManagerViewModel({
    List<StreamRuleEntryViewData> rules = const <StreamRuleEntryViewData>[],
    this.autoSelectSource = false,
    this.preview,
    this.isLoading = false,
    this.loadingStageLabel,
    this.loadingProgress,
    this.errorMessage,
  }) : rules = List.unmodifiable(rules);
  late final bounds = _bounds();
  Map<(String, String)?, (int, int)> _bounds() {
    final result = <(String, String)?, (int, int)>{};
    for (final (i, r) in rules.indexed) {
      result[r.orderGroup] = (result[r.orderGroup]?.$1 ?? i, i);
    }
    return result;
  }

  final List<StreamRuleEntryViewData> rules;
  final bool autoSelectSource;
  final StreamRuleImportPreview? preview;
  final bool isLoading;
  final String? loadingStageLabel;
  final double? loadingProgress;
  final String? errorMessage;
}

class StreamRuleView extends StatefulWidget {
  const StreamRuleView({
    super.key,
    required this.model,
    this.onPickJsonFiles,
    this.onPreviewImport,
    this.onCancelPreview,
    this.onConfirmImport,
    this.onCancelLoading,
    this.onRetryLoading,
    this.onToggleRule,
    this.onDeleteRule,
    this.onDiagnoseRule,
    this.onMoveRule,
    this.onRollbackRule,
    this.onAutoSelectSourceChanged,
  });

  final StreamRuleManagerViewModel model;
  final Future<List<String>?> Function()? onPickJsonFiles;
  final ValueChanged<List<String>>? onPreviewImport;
  final VoidCallback? onCancelPreview;
  final VoidCallback? onConfirmImport;
  final VoidCallback? onCancelLoading;
  final VoidCallback? onRetryLoading;
  final void Function(String ruleId, bool enabled)? onToggleRule;
  final ValueChanged<String>? onDeleteRule;
  final Future<void> Function(
    StreamRuleEntryViewData rule,
    StreamRuleDiagnosticInput input,
    StreamRuleDiagnosticProgress onProgress,
  )?
  onDiagnoseRule;

  /// [toIndex] is the final zero-based index after the move.
  final void Function(int fromIndex, int toIndex)? onMoveRule;
  final ValueChanged<String>? onRollbackRule;
  final ValueChanged<bool>? onAutoSelectSourceChanged;

  @override
  State<StreamRuleView> createState() => _StreamRuleViewState();
}

class _StreamRuleViewState extends State<StreamRuleView> {
  final TextEditingController _pasteController = TextEditingController();
  String? _inputError;

  @override
  void dispose() {
    _pasteController.dispose();
    super.dispose();
  }

  Future<void> _pickJsonFiles() async {
    final picker = widget.onPickJsonFiles;
    if (picker == null || widget.model.isLoading) return;
    List<String>? payloads;
    try {
      payloads = await picker();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _inputError = '选择 JSON 文件失败，请重试。';
      });
      return;
    }
    if (!mounted) return;
    if (payloads == null || payloads.isEmpty) return;
    setState(() {
      _inputError = null;
    });
    widget.onPreviewImport?.call(payloads);
  }

  void _previewPaste() {
    if (widget.model.isLoading) return;
    final text = _pasteController.text.trim();
    if (text.isEmpty) {
      setState(() {
        _inputError = '请先粘贴 JSON 内容或选择 JSON 文件';
      });
      return;
    }
    setState(() {
      _inputError = null;
    });
    widget.onPreviewImport?.call(<String>[text]);
  }

  Future<void> _confirmDelete(StreamRuleEntryViewData rule) async {
    final tokens = VelaAppearanceScope.of(context);
    final confirmed = await showControlCenterDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: const Text(
          '删除播放来源规则',
          style: TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '确定删除规则「${rule.name}」吗？已有观看进度与作品资料不会受到影响。',
          style: const TextStyle(
            color: Colors.white70,
            fontSize: VelaTypographyTokens.body,
            height: 1.5,
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          OutlinedButton(
            key: const ValueKey<String>('stream-rule-confirm-delete'),
            style: OutlinedButton.styleFrom(
              foregroundColor: kControlCenterDanger,
              side: const BorderSide(color: kControlCenterDanger),
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      widget.onDeleteRule?.call(rule.ruleId);
    }
  }

  Future<void> _openDiagnostic(StreamRuleEntryViewData rule) async {
    final runner = widget.onDiagnoseRule;
    if (runner == null) return;
    await showControlCenterDialog<void>(
      context: context,
      builder: (_) => StreamRuleDiagnosticDialog(rule: rule, runner: runner),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    // Keep both order endpoints reachable together in compact lists.
    final compact = model.rules.length <= 3;
    Widget row(int index) {
      final rule = model.rules[index];
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: _buildRuleRow(
          tokens,
          model.bounds[rule.orderGroup]!,
          rule,
          index,
        ),
      );
    }

    return ColoredBox(
      color: tokens.stageMaskColor,
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(28, 20, 28, 28),
            sliver: SliverMainAxisGroup(
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _buildHeader(tokens, model),
                      const SizedBox(height: 14),
                      if (model.isLoading) ...<Widget>[
                        _buildLoadingCard(tokens, model),
                        const SizedBox(height: 12),
                      ],
                      if (model.errorMessage != null) ...<Widget>[
                        _buildErrorCard(tokens, model),
                        const SizedBox(height: 12),
                      ],
                      if (model.rules.isEmpty &&
                          model.preview == null &&
                          !model.isLoading) ...<Widget>[
                        _buildEmptyGuide(tokens),
                        const SizedBox(height: 14),
                      ],
                      _buildImportCard(tokens, model),
                      if (model.preview != null) ...<Widget>[
                        const SizedBox(height: 14),
                      ],
                    ],
                  ),
                ),
                if (model.preview != null)
                  _buildPreviewCard(tokens, model, model.preview!),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 14),
                    child: _buildRulesSection(tokens, model),
                  ),
                ),
                SliverList.builder(
                  itemCount: compact && model.rules.isNotEmpty
                      ? 1
                      : model.rules.length,
                  itemBuilder: (_, index) => compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: List.generate(model.rules.length, row),
                        )
                      : row(index),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(VelaVisualTokens tokens, StreamRuleManagerViewModel model) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.playlist_add_check_rounded,
              size: 20,
              color: tokens.accentColor,
            ),
            const SizedBox(width: 8),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '播放来源管理',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: VelaTypographyTokens.display,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text(
                    '管理自行导入的播放来源规则。',
                    style: controlCenterSecondaryText,
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
          decoration: BoxDecoration(
            color: tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Row(
            children: <Widget>[
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '自动选择播放来源',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.body,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    SizedBox(height: 3),
                    Text(
                      '播放时优先使用排序靠前且兼容、已启用的来源。',
                      style: controlCenterSecondaryText,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Switch(
                key: const ValueKey<String>('stream-rule-auto-source'),
                value: model.autoSelectSource,
                onChanged: widget.onAutoSelectSourceChanged,
                activeThumbColor: tokens.accentColor,
                activeTrackColor: tokens.accentColor.withValues(alpha: 0.28),
                inactiveThumbColor: Colors.white70,
                inactiveTrackColor: tokens.insetSurfaceColor,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLoadingCard(
    VelaVisualTokens tokens,
    StreamRuleManagerViewModel model,
  ) {
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  model.loadingStageLabel ?? '正在处理规则…',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (widget.onCancelLoading != null)
                TextButton(
                  key: const ValueKey<String>('stream-rule-cancel-loading'),
                  onPressed: widget.onCancelLoading,
                  child: const Text('取消加载'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: model.loadingProgress,
              minHeight: 4,
              backgroundColor: Colors.white12,
              valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorCard(
    VelaVisualTokens tokens,
    StreamRuleManagerViewModel model,
  ) {
    return Container(
      key: const ValueKey<String>('stream-rule-error'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: kControlCenterDanger.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(
          color: kControlCenterDanger.withValues(alpha: 0.38),
        ),
      ),
      child: Row(
        children: <Widget>[
          const Icon(
            Icons.error_outline_rounded,
            size: 16,
            color: kControlCenterDanger,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              model.errorMessage!,
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
          if (widget.onRetryLoading != null)
            TextButton(
              key: const ValueKey<String>('stream-rule-retry'),
              onPressed: widget.onRetryLoading,
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyGuide(VelaVisualTokens tokens) {
    return Container(
      key: const ValueKey<String>('stream-rule-empty-guide'),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.playlist_add_rounded,
            size: 34,
            color: tokens.accentColor,
          ),
          const SizedBox(width: 14),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '还没有播放来源规则',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.title,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                SizedBox(height: 6),
                Text(
                  '选择本地 JSON 文件，或粘贴规则内容后批量预览并导入。\n'
                  '本页不内置任何站点规则或示例内容。',
                  style: TextStyle(
                    color: Colors.white60,
                    fontSize: VelaTypographyTokens.label,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildImportCard(
    VelaVisualTokens tokens,
    StreamRuleManagerViewModel model,
  ) {
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const ControlCenterSectionTitle(title: '导入规则'),
          const Text(
            '支持选择一个或多个 JSON 文件，或直接粘贴规则内容；导入前会先批量预览。',
            style: controlCenterSecondaryText,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const ValueKey<String>('stream-rule-pick-json'),
                style: _secondaryOutlinedStyle(tokens),
                onPressed:
                    widget.onPickJsonFiles != null && !model.isLoading
                    ? () => unawaited(_pickJsonFiles())
                    : null,
                icon: const Icon(Icons.folder_open_rounded, size: 16),
                label: const Text('选择 JSON 文件'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ControlCenterTextField(
            fieldKey: const ValueKey<String>('stream-rule-paste-field'),
            controller: _pasteController,
            maxLines: 4,
            minLines: 3,
            hintText: '粘贴 JSON 规则内容',
            outline: true,
            onChanged: (_) {
              if (_inputError != null) {
                setState(() {
                  _inputError = null;
                });
              }
            },
          ),
          if (_inputError != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              _inputError!,
              key: const ValueKey<String>('stream-rule-input-error'),
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              key: const ValueKey<String>('stream-rule-preview-paste'),
              style: _accentOutlinedStyle(tokens),
              onPressed: widget.onPreviewImport != null && !model.isLoading
                  ? _previewPaste
                  : null,
              icon: const Icon(Icons.fact_check_outlined, size: 16),
              label: const Text('解析并预览'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewCard(
    VelaVisualTokens tokens,
    StreamRuleManagerViewModel model,
    StreamRuleImportPreview preview,
  ) {
    return DecoratedSliver(
      key: const ValueKey<String>('stream-rule-preview'),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      sliver: SliverPadding(
        padding: const EdgeInsets.all(17),
        sliver: SliverMainAxisGroup(
          slivers: [
            SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const ControlCenterSectionTitle(title: '导入预览'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      for (final disposition
                          in StreamRuleImportDisposition.values)
                        _StatusTag(
                          key: ValueKey<String>(
                            'stream-rule-preview-count-${disposition.name}',
                          ),
                          label:
                              '${disposition.label} ${preview.countOf(disposition)}',
                          color: _dispositionColor(disposition),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '冲突项确认后会更新现有规则，并保留回滚入口。',
                    style: controlCenterSecondaryText,
                  ),
                  const SizedBox(height: 10),
                  if (preview.entries.isEmpty)
                    const Text('未解析到规则条目', style: controlCenterSecondaryText),
                ],
              ),
            ),
            SliverList.builder(
              itemCount: preview.entries.length,
              itemBuilder: (_, index) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: _buildPreviewEntry(
                  tokens,
                  index,
                  preview.entries[index],
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 6),
                  if (!preview.hasActionableEntries) ...<Widget>[
                    const Text(
                      '没有可导入的新增或冲突更新条目。',
                      style: controlCenterSecondaryText,
                    ),
                    const SizedBox(height: 8),
                  ],
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: <Widget>[
                      TextButton(
                        key: const ValueKey<String>(
                          'stream-rule-cancel-preview',
                        ),
                        onPressed: widget.onCancelPreview,
                        child: const Text('取消预览'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        key: const ValueKey<String>(
                          'stream-rule-confirm-import',
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: tokens.accentColor,
                          foregroundColor: tokens.onAccentColor,
                          shape: const RoundedRectangleBorder(
                            borderRadius:
                                VelaVisualTokensFlutterX.controlRadius,
                          ),
                        ),
                        onPressed:
                            preview.hasActionableEntries &&
                                widget.onConfirmImport != null &&
                                !model.isLoading
                            ? widget.onConfirmImport
                            : null,
                        child: const Text('确认导入'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewEntry(
    VelaVisualTokens tokens,
    int index,
    StreamRuleImportPreviewEntry entry,
  ) {
    final title = entry.name?.trim();
    final meta = <String>[
      if (entry.ruleId != null && entry.ruleId!.trim().isNotEmpty)
        entry.ruleId!.trim(),
      if (entry.versionLabel != null && entry.versionLabel!.trim().isNotEmpty)
        entry.versionLabel!.trim(),
    ];
    final message = entry.message?.trim();
    return Container(
      key: ValueKey<String>('stream-rule-preview-entry-$index'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _StatusTag(
            label: entry.disposition.label,
            color: _dispositionColor(entry.disposition),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title == null || title.isEmpty ? '未命名规则' : title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (meta.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    meta.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ],
                if (!entry.compatible) ...<Widget>[
                  const SizedBox(height: 2),
                  const Text(
                    '不兼容',
                    style: TextStyle(
                      color: kControlCenterWarning,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ],
                if (message != null && message.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    message,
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
        ],
      ),
    );
  }

  Widget _buildRulesSection(
    VelaVisualTokens tokens,
    StreamRuleManagerViewModel model,
  ) {

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Expanded(
              child: Text(
                '已保存规则',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Text(
              '${model.rules.length} 条',
              style: const TextStyle(
                color: Colors.white54,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (model.rules.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: tokens.surfaceColor,
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: const Text(
              '导入并确认后，规则会显示在这里。',
              style: controlCenterSecondaryText,
            ),
          ),
      ],
    );
  }

  Widget _buildRuleRow(
    VelaVisualTokens tokens,
    (int, int) bounds,
    StreamRuleEntryViewData rule,
    int index,
  ) {
    final recentLabel = rule.lastPlayedAt == null
        ? '暂无实播'
        : '最近实播 ${_formatDateTime(rule.lastPlayedAt!)}';

    return Container(
      key: ValueKey<String>('stream-rule-row-${rule.ruleId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      rule.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.title,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (rule.versionLabel != null &&
                        rule.versionLabel!.trim().isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        rule.versionLabel!.trim(),
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Switch(
                key: ValueKey<String>('stream-rule-toggle-${rule.ruleId}'),
                value: rule.enabled,
                onChanged: widget.onToggleRule == null
                    ? null
                    : (value) => widget.onToggleRule!(rule.ruleId, value),
                activeThumbColor: tokens.accentColor,
                activeTrackColor: tokens.accentColor.withValues(alpha: 0.28),
                inactiveThumbColor: Colors.white70,
                inactiveTrackColor: tokens.insetSurfaceColor,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              _StatusTag(
                key: ValueKey<String>(
                  'stream-rule-imported-${rule.ruleId}',
                ),
                label: rule.imported ? '已导入' : '未导入',
                color: rule.imported ? const Color(0xFF4ADE80) : Colors.white54,
              ),
              _StatusTag(
                key: ValueKey<String>(
                  'stream-rule-compatible-${rule.ruleId}',
                ),
                label: rule.compatible ? '兼容' : '不兼容',
                color: rule.compatible ? const Color(0xFF4ADE80) : kControlCenterWarning,
              ),
              _StatusTag(
                key: ValueKey<String>(
                  'stream-rule-enabled-${rule.ruleId}',
                ),
                label: rule.enabled ? '已启用' : '已停用',
                color: rule.enabled ? tokens.accentSoftColor : Colors.white54,
              ),
              _StatusTag(
                key: ValueKey<String>('stream-rule-recent-${rule.ruleId}'),
                label: recentLabel,
                color: rule.lastPlayedAt == null
                    ? Colors.white54
                    : tokens.accentSoftColor,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              ...ruleOrderButtons(
                prefix: 'stream-rule-move',
                id: rule.ruleId,
                index: index,
                first: bounds.$1,
                last: bounds.$2,
                style: _secondaryOutlinedStyle(tokens),
                onMove: widget.onMoveRule == null
                    ? null
                    : (target) => widget.onMoveRule!(index, target),
              ),
              OutlinedButton(
                key: ValueKey<String>('stream-rule-test-${rule.ruleId}'),
                style: _secondaryOutlinedStyle(tokens),
                onPressed: widget.onDiagnoseRule == null
                    ? null
                    : () => unawaited(_openDiagnostic(rule)),
                child: const Text('测试'),
              ),
              if (rule.canRollback)
                OutlinedButton(
                  key: ValueKey<String>(
                    'stream-rule-rollback-${rule.ruleId}',
                  ),
                  style: _secondaryOutlinedStyle(tokens),
                  onPressed: widget.onRollbackRule == null
                      ? null
                      : () => widget.onRollbackRule!(rule.ruleId),
                  child: const Text('回滚更新'),
                ),
              OutlinedButton(
                key: ValueKey<String>('stream-rule-delete-${rule.ruleId}'),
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
                onPressed: widget.onDeleteRule == null
                    ? null
                    : () => unawaited(_confirmDelete(rule)),
                child: const Text('删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Color _dispositionColor(StreamRuleImportDisposition disposition) =>
      switch (disposition) {
        StreamRuleImportDisposition.added => const Color(0xFF4ADE80),
        StreamRuleImportDisposition.duplicate => Colors.white54,
        StreamRuleImportDisposition.conflict => kControlCenterWarning,
        StreamRuleImportDisposition.invalid => kControlCenterDanger,
        StreamRuleImportDisposition.unsupported => const Color(0xFFFF8A65),
      };

  String _formatDateTime(DateTime value) {
    final local = value.toLocal();
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    final hour = local.hour.toString().padLeft(2, '0');
    final minute = local.minute.toString().padLeft(2, '0');
    return '$month-$day $hour:$minute';
  }

  ButtonStyle _secondaryOutlinedStyle(VelaVisualTokens tokens) =>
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

class StreamRuleDiagnosticDialog extends StatefulWidget {
  const StreamRuleDiagnosticDialog({
    super.key,
    required this.rule,
    required this.runner,
  });

  final StreamRuleEntryViewData rule;
  final Future<void> Function(
    StreamRuleEntryViewData rule,
    StreamRuleDiagnosticInput input,
    StreamRuleDiagnosticProgress onProgress,
  )
  runner;

  @override
  State<StreamRuleDiagnosticDialog> createState() =>
      _StreamRuleDiagnosticDialogState();
}

class _StreamRuleDiagnosticDialogState
    extends State<StreamRuleDiagnosticDialog> {
  final TextEditingController _titleController = TextEditingController(
    text: '葬送的芙莉莲',
  );
  final TextEditingController _seasonController = TextEditingController(
    text: '1',
  );
  final TextEditingController _episodeController = TextEditingController(
    text: '1',
  );
  final TextEditingController _seasonEpisodeController = TextEditingController();
  final Map<int, StreamRuleDiagnosticStep> _steps =
      <int, StreamRuleDiagnosticStep>{};
  bool _running = false;
  String? _error;
  int _runToken = 0;

  static const List<String> _stepTitles = <String>[
    '搜索',
    '匹配',
    '章节',
    '嗅探/解析',
    '租约校验',
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_run());
    });
  }

  @override
  void dispose() {
    _titleController.dispose();
    _seasonController.dispose();
    _episodeController.dispose();
    _seasonEpisodeController.dispose();
    super.dispose();
  }

  String _reportText() {
    final buffer = StringBuffer('规则：${widget.rule.name}\n');
    final seasonEpisode = _seasonEpisodeController.text.trim();
    buffer.writeln(
      '测试：${_titleController.text.trim()} / 第 ${_seasonController.text.trim()} 季 / '
      '第 ${_episodeController.text.trim()} 集'
      '${seasonEpisode.isEmpty ? '' : ' / 季内第 $seasonEpisode 集'}',
    );
    for (var i = 1; i <= 5; i++) {
      final step = _steps[i];
      buffer.writeln('$i. ${step?.title ?? _stepTitles[i - 1]}');
      if (step != null) buffer.writeln(step.detail);
    }
    if (_error != null) buffer.writeln('错误：$_error');
    return buffer.toString();
  }

  Future<void> _run() async {
    if (_running) return;
    final title = _titleController.text.trim();
    final season = int.tryParse(_seasonController.text.trim());
    final episode = int.tryParse(_episodeController.text.trim());
    final seasonEpisodeRaw = _seasonEpisodeController.text.trim();
    final seasonEpisode = seasonEpisodeRaw.isEmpty
        ? null
        : int.tryParse(seasonEpisodeRaw);
    if (title.isEmpty ||
        season == null ||
        season < 1 ||
        episode == null ||
        episode < 1 ||
        (seasonEpisodeRaw.isNotEmpty &&
            (seasonEpisode == null || seasonEpisode < 1))) {
      setState(
        () => _error = '请输入有效的番名、季数（≥1）、集数（≥1）和可选的季内集数（≥1）',
      );
      return;
    }
    final token = ++_runToken;
    setState(() {
      _running = true;
      _error = null;
      _steps.clear();
    });
    try {
      await widget.runner(
        widget.rule,
        StreamRuleDiagnosticInput(
          title: title,
          season: season,
          episode: episode,
          seasonEpisode: seasonEpisode,
        ),
        (step) {
          if (!mounted || token != _runToken) return;
          setState(() => _steps[step.index] = step);
        },
      );
    } catch (_) {
      if (mounted && token == _runToken) {
        setState(() => _error = '诊断执行失败，请检查网络或规则配置');
      }
    } finally {
      if (mounted && token == _runToken) {
        setState(() => _running = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return AlertDialog(
      key: const ValueKey<String>('stream-rule-diagnostic-dialog'),
      backgroundColor: tokens.surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      title: Text(
        '测试诊断 · ${widget.rule.name}',
        style: const TextStyle(
          color: Colors.white,
          fontSize: VelaTypographyTokens.display,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: SizedBox(
        width: 680,
        height: 540,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                SizedBox(
                  width: 240,
                  child: TextField(
                    key: const ValueKey<String>(
                      'stream-rule-diagnostic-title',
                    ),
                    controller: _titleController,
                    decoration: const InputDecoration(labelText: '番名'),
                  ),
                ),
                SizedBox(
                  width: 100,
                  child: TextField(
                    key: const ValueKey<String>(
                      'stream-rule-diagnostic-season',
                    ),
                    controller: _seasonController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '季数'),
                  ),
                ),
                SizedBox(
                  width: 100,
                  child: TextField(
                    key: const ValueKey<String>(
                      'stream-rule-diagnostic-episode',
                    ),
                    controller: _episodeController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '集数'),
                  ),
                ),
                SizedBox(
                  width: 130,
                  child: TextField(
                    key: const ValueKey<String>(
                      'stream-rule-diagnostic-season-episode',
                    ),
                    controller: _seasonEpisodeController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: '季内集数（可选）',
                    ),
                  ),
                ),
                OutlinedButton(
                  key: const ValueKey<String>(
                    'stream-rule-diagnostic-run',
                  ),
                  onPressed: _running ? null : () => unawaited(_run()),
                  child: Text(_running ? '测试中…' : '开始测试'),
                ),
                OutlinedButton(
                  key: const ValueKey<String>(
                    'stream-rule-diagnostic-copy',
                  ),
                  onPressed: () => unawaited(
                    Clipboard.setData(ClipboardData(text: _reportText())),
                  ),
                  child: const Text('复制结果'),
                ),
              ],
            ),
            if (_error != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: const TextStyle(
                  color: kControlCenterDanger,
                  fontSize: VelaTypographyTokens.body,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (var i = 1; i <= 5; i++)
                      Container(
                        key: ValueKey<String>(
                          'stream-rule-diagnostic-step-$i',
                        ),
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: tokens.insetSurfaceColor,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: tokens.hairlineBorderColor,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '$i. ${_steps[i]?.title ?? _stepTitles[i - 1]}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                                fontSize: VelaTypographyTokens.body,
                              ),
                            ),
                            const SizedBox(height: 4),
                            SelectableText(
                              _steps[i]?.detail ??
                                  (_running ? '执行中…' : '等待执行'),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: VelaTypographyTokens.caption,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('stream-rule-diagnostic-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _StatusTag extends StatelessWidget {
  const _StatusTag({super.key, required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: color,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
