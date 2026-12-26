// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart' show StreamCoverCache;
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_matched_poster_flight.dart';
import '../stream_cover_image.dart';
import 'models.dart';

Widget relatedCards(
  VelaVisualTokens tokens,
  WorkDetailViewModel model,
  ValueChanged<BangumiSubjectCandidate>? open,
) {
  if (model.relatedGroups.isEmpty) {
    return Text(
      model.relatedLoading
          ? '正在查找关联系列…'
          : model.relatedFailed
          ? '关联系列加载失败，请刷新重试'
          : '暂无关联系列',
      style: TextStyle(color: tokens.textSecondaryColor),
    );
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final group in model.relatedGroups.entries) ...[
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            group.key,
            style: TextStyle(color: tokens.focusRingColor),
          ),
        ),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final subject in group.value)
              _RelatedCard(subject, open, key: ValueKey(subject.id)),
          ],
        ),
      ],
    ],
  );
}

class _RelatedCard extends StatefulWidget {
  const _RelatedCard(this.subject, this.open, {super.key});
  final BangumiSubjectCandidate subject;
  final ValueChanged<BangumiSubjectCandidate>? open;

  @override
  State<_RelatedCard> createState() => _RelatedCardState();
}

class _RelatedCardState extends State<_RelatedCard> {
  final poster = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final subject = widget.subject;
    final open = widget.open;
    final cover = subject.coverUrl?.trim();
    return Container(
      width: 220,
      decoration: tokens.glassRimDecoration(
        VelaVisualTokensFlutterX.cardRadius,
      ),
      child: Material(
        color: tokens.cardSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        child: InkWell(
          onTap: open == null
              ? null
              : () {
                  final source = poster.currentContext;
                  if (source != null) {
                    final file = StreamCoverCache.instance.peek(cover);
                    VelaPosterFlightScope.maybeOf(source)?.captureSource(
                      workKey: 'bangumi:${subject.id}',
                      sourceContext: source,
                      imageProvider: file == null ? null : FileImage(file),
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    );
                  }
                  open(subject);
                },
          borderRadius: VelaVisualTokensFlutterX.cardRadius,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                SizedBox(
                  key: poster,
                  width: 44,
                  height: 66,
                  child: cover == null || cover.isEmpty
                      ? Icon(Icons.movie_outlined, color: tokens.iconMutedColor)
                      : StreamCoverImage(
                          url: cover,
                          cacheWidth: 144,
                          borderRadius: VelaVisualTokensFlutterX.controlRadius,
                        ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    subject.nameCn.isEmpty ? subject.name : subject.nameCn,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: tokens.textPrimaryColor),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
