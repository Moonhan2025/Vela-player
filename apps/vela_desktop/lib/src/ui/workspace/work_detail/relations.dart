// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import 'models.dart';

Widget relatedCards(VelaVisualTokens tokens, WorkDetailViewModel model,
    ValueChanged<BangumiSubjectCandidate>? open) {
  if (model.relatedGroups.isEmpty) {
    return Text(model.relatedLoading ? '正在查找关联系列…'
        : model.relatedFailed ? '关联系列加载失败，请刷新重试' : '暂无关联系列',
        style: const TextStyle(color: Colors.white70));
  }
  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    for (final group in model.relatedGroups.entries) ...[
      Padding(padding: const EdgeInsets.symmetric(vertical: 12),
        child: Text(group.key, style: TextStyle(color: tokens.accentColor))),
      Wrap(spacing: 10, runSpacing: 10, children: [
        for (final subject in group.value)
          Material(
            color: tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            child: InkWell(
              onTap: open == null ? null : () => open(subject),
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
              child: SizedBox(width: 220, child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(subject.nameCn.isEmpty ? subject.name : subject.nameCn,
                    maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white)),
              )),
            ),
          ),
      ]),
    ],
  ]);
}
