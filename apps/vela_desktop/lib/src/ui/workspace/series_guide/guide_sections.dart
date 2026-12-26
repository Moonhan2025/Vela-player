// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import 'models_and_preview.dart';

Widget _buildGuideToolbar(
  VelaVisualTokens tokens, {
  required bool hasContent,
  required VoidCallback? pick,
  required VoidCallback? undo,
  required VoidCallback? onClose,
}) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(28, 20, 28, 12),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(
          Icons.auto_stories_outlined,
          size: 22,
          color: tokens.accentColor,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '系列指南',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '仅从你明确选择的本机 Vela-Series JSON 文件加载；文档自述来源不等同官方审核。',
                style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        OutlinedButton.icon(
          key: const ValueKey<String>('series-guide-binding-pick-file'),
          style: OutlinedButton.styleFrom(
            foregroundColor: tokens.focusRingColor,
            side: BorderSide(color: tokens.accentColor),
            minimumSize: const Size(0, 34),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: pick,
          icon: const Icon(Icons.file_open_outlined, size: 16),
          label: Text(hasContent ? '重新选择 JSON 文件' : '选择 Vela-Series JSON 文件'),
        ),
        if (undo != null) ...<Widget>[
          const SizedBox(width: 8),
          OutlinedButton.icon(
            key: const ValueKey<String>(
              'series-guide-binding-undo-manual',
            ),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.textSecondaryColor,
              side: BorderSide(color: tokens.hairlineBorderColor),
              minimumSize: const Size(0, 34),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: undo,
            icon: const Icon(Icons.undo_rounded, size: 16),
            label: const Text('撤销整理'),
          ),
        ],
        if (onClose != null) ...<Widget>[
          const SizedBox(width: 8),
          TextButton(
            key: const ValueKey<String>('series-guide-binding-close'),
            onPressed: onClose,
            child: const Text('返回'),
          ),
        ],
      ],
    ),
  );
}

Widget _buildPreviewCard(
  VelaVisualTokens tokens,
  SeriesGuidePreview preview, {
  required VoidCallback confirm,
  required VoidCallback cancel,
}) {
  final document = preview.readResult.document;
  final reviewSource = preview.readResult.reviewSource?.trim();
  final reviewedAt = preview.readResult.reviewedAt;
  final children = <Widget>[
    Row(
      children: <Widget>[
        Icon(Icons.fact_check_outlined, size: 18, color: tokens.accentColor),
        const SizedBox(width: 8),
        Text(
          '导入前预览',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    ),
    const SizedBox(height: 8),
    Text(
      '文件：${preview.fileName}',
      style: TextStyle(
        color: tokens.textSecondaryColor,
        fontSize: VelaTypographyTokens.label,
      ),
    ),
    if (preview.isError)
      Container(
        key: const ValueKey<String>('series-guide-binding-preview-error'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: tokens.statusBg(tokens.dangerColor),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(
            color: tokens.statusBorder(tokens.dangerColor),
          ),
        ),
        child: Text(
          preview.readResult.message,
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.label,
          ),
        ),
      )
    else if (document != null) ...<Widget>[
      const SizedBox(height: 4),
      Text(
        '文档版本 v${document.version} · 文档自述来源：'
        '${reviewSource == null || reviewSource.isEmpty ? '未声明' : reviewSource}'
        '（非官方审核）',
        style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
      ),
      if (reviewedAt != null)
        Text(
          '文档自述时间：${_formatDateTime(reviewedAt.toUtc())}',
          style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
        ),
      const SizedBox(height: 4),
      Text(
        '关联本地确认：${preview.confirmedWorkCount}/${preview.guideWorkCount} 部作品 · '
        '${preview.confirmedSegmentCount}/${preview.guideSegmentCount} 个分段',
        style: TextStyle(
          color: tokens.textPrimaryColor,
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      ),
      if (preview.unknownRelations.isNotEmpty) ...<Widget>[
        const SizedBox(height: 4),
        Text(
          '存在未确认关系，确认导入后将退回作品列表。',
          key: const ValueKey<String>('series-guide-preview-unknown-relations'),
          style: TextStyle(
            color: tokens.statusFg(kControlCenterWarning),
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
      ],
      if (preview.degradedToWorksList) ...<Widget>[
        const SizedBox(height: 4),
        Text(preview.message, style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
      ],
      const SizedBox(height: 8),
      for (final work in preview.works) ...<Widget>[
        _buildPreviewWorkRow(tokens, work),
        const SizedBox(height: 6),
      ],
    ],
    const SizedBox(height: 8),
    Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: <Widget>[
        if (preview.canConfirm) ...<Widget>[
          FilledButton(
            key: const ValueKey<String>('series-guide-binding-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: tokens.accentColor,
              foregroundColor: tokens.onAccentColor,
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: confirm,
            child: const Text('确认导入'),
          ),
          const SizedBox(width: 8),
        ],
        TextButton(
          key: const ValueKey<String>('series-guide-binding-cancel'),
          onPressed: cancel,
          child: const Text('取消'),
        ),
      ],
    ),
  ];
  return Container(
    key: const ValueKey<String>('series-guide-binding-preview'),
    constraints: const BoxConstraints(maxHeight: 420),
    decoration: BoxDecoration(
      color: tokens.surfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      border: Border.all(color: tokens.hairlineBorderColor),
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );
}

Widget _buildPreviewWorkRow(
  VelaVisualTokens tokens,
  SeriesGuidePreviewWork previewWork,
) {
  return Container(
    key: ValueKey<String>(
      'series-guide-preview-work-${previewWork.work.id}',
    ),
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
          previewWork.work.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.body,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          previewWork.isConfirmed
              ? '已关联本地：${previewWork.confirmedTitle ?? previewWork.confirmedLocalId}'
                    '（${previewWork.confirmedEpisodeCount}/${previewWork.guideEpisodeCount} 集）'
              : '未关联本地已确认条目',
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
        if (previewWork.hasUnknownRelation) ...<Widget>[
          const SizedBox(height: 2),
          Text(
            '关系未确认',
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

Widget buildEmptyState(VelaVisualTokens tokens) {
  return SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(28, 8, 28, 28),
    child: Container(
      key: const ValueKey<String>('series-guide-binding-empty'),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Text(
        '请选择本机 Vela-Series JSON 文件加载系列指南；加载前会先显示导入预览。',
        style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
      ),
    ),
  );
}

String _formatDateTime(DateTime value) {
  final month = value.month.toString().padLeft(2, '0');
  final day = value.day.toString().padLeft(2, '0');
  final hour = value.hour.toString().padLeft(2, '0');
  final minute = value.minute.toString().padLeft(2, '0');
  return '$month-$day $hour:$minute';
}

Widget buildGuideSections(
  VelaVisualTokens tokens, {
  required bool hasContent,
  required VoidCallback? pick,
  required VoidCallback? undo,
  required VoidCallback? onClose,
  required String? notice,
  required SeriesGuidePreview? preview,
  required VoidCallback confirm,
  required VoidCallback cancel,
  required Widget content,
}) {
  return ColoredBox(
    color: tokens.stageMaskColor,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildGuideToolbar(
          tokens,
          hasContent: hasContent,
          pick: pick,
          undo: undo,
          onClose: onClose,
        ),
        if (notice != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 0, 28, 8),
            child: Container(
              key: const ValueKey<String>('series-guide-binding-notice'),
              padding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 9,
              ),
              decoration: BoxDecoration(
                color: tokens.statusBg(kControlCenterWarning),
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(
                  color: tokens.statusBorder(kControlCenterWarning),
                ),
              ),
              child: Text(
                notice,
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.label,
                ),
              ),
            ),
          ),
        if (preview != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 0, 28, 8),
            child: _buildPreviewCard(
              tokens,
              preview,
              confirm: confirm,
              cancel: cancel,
            ),
          ),
        Expanded(child: content),
      ],
    ),
  );
}
