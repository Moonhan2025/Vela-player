// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_spring_motion.dart';
import '../../vela_micro_widgets.dart';
import '../stream_cover_image.dart';
import '../workspace_transition.dart';
import 'models.dart';

void _openSubject(
  GlobalKey poster,
  BangumiSubjectCandidate subject,
  VoidCallback onOpen,
) {
  final image = poster.currentWidget;
  final context = poster.currentContext;
  if (image is StreamCoverImage && context != null) {
    StreamCoverImage.captureSource(
      context,
      workKey: StreamCoverImage.workKeyFor(subject),
      url: image.url,
      cacheWidth: image.cacheWidth,
      borderRadius: image.borderRadius,
    );
  }
  onOpen();
}

class SubjectCard extends StatefulWidget {
  const SubjectCard({
    super.key,
    required this.section,
    required this.subject,
    required this.tokens,
    required this.isFavorite,
    required this.onOpen,
    required this.onToggleFavorite,
  });

  final StreamDiscoverySection section;
  final BangumiSubjectCandidate subject;
  final VelaVisualTokens tokens;
  final bool isFavorite;
  final VoidCallback onOpen;
  final VoidCallback? onToggleFavorite;

  @override
  State<SubjectCard> createState() => _SubjectCardState();
}

class _SubjectCardState extends State<SubjectCard> {
  final _poster = GlobalKey();
  bool _hovered = false;

  void _open() => _openSubject(_poster, widget.subject, widget.onOpen);

  @override
  Widget build(BuildContext context) {
    final subject = widget.subject;
    final tokens = widget.tokens;
    final isFavorite = widget.isFavorite;
    final onToggleFavorite = widget.onToggleFavorite;
    final nameCn = subject.nameCn.trim();
    final name = subject.name.trim();
    final title = nameCn.isNotEmpty
        ? nameCn
        : (name.isNotEmpty ? name : '未命名作品');
    final favoriteButton = onToggleFavorite == null
        ? null
        : AnimatedOpacity(
            duration: workspaceMotionDisabled(context)
                ? Duration.zero
                : const Duration(milliseconds: 140),
            opacity: isFavorite || _hovered ? 1.0 : 0.0,
            alwaysIncludeSemantics: true,
            child: VelaFocusableButton(
              key: ValueKey<String>(
                'stream-discovery-favorite-${widget.section.name}-${subject.id}',
              ),
              label: isFavorite ? '取消收藏 $title' : '收藏 $title',
              onActivate: onToggleFavorite,
              child: ExcludeSemantics(
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onToggleFavorite,
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: isFavorite
                            ? tokens.accentColor
                            : tokens.curtainColor.withValues(alpha: .68),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isFavorite
                              ? tokens.accentColor
                              : tokens.playbackForeground.withValues(
                                  alpha: .18,
                                ),
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        isFavorite
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_border_rounded,
                        size: 16,
                        color: isFavorite
                            ? tokens.onAccentColor
                            : tokens.playbackForeground,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          VelaTactilePress(
            child: AspectRatio(
              aspectRatio: 2 / 3,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  VelaFocusableButton(
                    key: ValueKey<String>(
                      'stream-discovery-subject-${widget.section.name}-${subject.id}',
                    ),
                    label: '查看作品：$title',
                    onActivate: _open,
                    child: ExcludeSemantics(
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _open,
                          child: _SubjectCover(
                            poster: _poster,
                            subject: subject,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (favoriteButton != null)
                    Positioned(right: 8, top: 8, child: favoriteButton),
                ],
              ),
            ),
          ),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _open,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 8, 2, 0),
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                    height: 1.25,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SubjectCover extends StatelessWidget {
  const _SubjectCover({required this.poster, required this.subject});

  final GlobalKey poster;

  final BangumiSubjectCandidate subject;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final placeholder = ColoredBox(
      color: tokens.insetSurfaceColor,
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          color: tokens.iconMutedColor,
          size: 28,
        ),
      ),
    );
    final url = streamDiscoveryCoverUrl(subject.coverUrl);
    final cacheWidth = canonicalPosterCacheWidth(
      MediaQuery.devicePixelRatioOf(context),
    );
    return StreamCoverImage(
      key: poster,
      workKey: StreamCoverImage.workKeyFor(subject),
      borderRadius: VelaVisualTokensFlutterX.posterRadius,
      url: url,
      cacheWidth: cacheWidth,
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      gaplessPlayback: true,
      placeholder: placeholder,
    );
  }
}

class CalendarSortPill extends StatelessWidget {
  const CalendarSortPill({
    super.key,
    required this.label,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final status = tokens.statusColors(tokens.accentColor);
    return VelaFocusableButton(
      label: label,
      selected: selected,
      onActivate: onTap,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: AnimatedContainer(
              duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
              decoration: BoxDecoration(
                color: selected ? status.bg : null,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                label,
                style: TextStyle(
                  color: selected ? status.fg : tokens.textSecondaryColor,
                  fontSize: VelaTypographyTokens.caption,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CalendarDayPill extends StatefulWidget {
  const CalendarDayPill({
    super.key,
    required this.label,
    required this.count,
    required this.isToday,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool isToday;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  State<CalendarDayPill> createState() => _CalendarDayPillState();
}

class _CalendarDayPillState extends State<CalendarDayPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = widget.tokens;
    final bg = widget.selected
        ? tokens.accentColor
        : (_hovered ? tokens.controlHoverFillColor : tokens.surfaceColor);
    final fg = widget.selected
        ? tokens.onAccentColor
        : (widget.isToday ? tokens.focusRingColor : tokens.textSecondaryColor);
    return VelaFocusableButton(
      label: '${widget.label}${widget.isToday ? '，今天' : ''}，${widget.count} 部更新',
      selected: widget.selected,
      onActivate: widget.onTap,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: widget.selected
                      ? tokens.accentColor
                      : (widget.isToday
                            ? tokens.accentColor.withValues(alpha: 0.45)
                            : tokens.hairlineBorderColor),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    widget.label,
                    style: TextStyle(
                      color: fg,
                      fontSize: VelaTypographyTokens.body,
                      fontWeight: widget.selected || widget.isToday
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                  if (widget.isToday) ...<Widget>[
                    const SizedBox(width: 4),
                    Text(
                      '今天',
                      style: TextStyle(
                        color: fg,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                  const SizedBox(width: 6),
                  Text(
                    '${widget.count}',
                    style: TextStyle(
                      color: widget.selected ? fg : tokens.textMutedColor,
                      fontSize: VelaTypographyTokens.caption,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CalendarHorizontalCard extends StatefulWidget {
  const CalendarHorizontalCard({
    super.key,
    required this.subject,
    required this.tokens,
    required this.isFavorite,
    required this.onOpen,
    this.onToggleFavorite,
  });

  final BangumiSubjectCandidate subject;
  final VelaVisualTokens tokens;
  final bool isFavorite;
  final VoidCallback onOpen;
  final VoidCallback? onToggleFavorite;

  @override
  State<CalendarHorizontalCard> createState() => _CalendarHorizontalCardState();
}

class _CalendarHorizontalCardState extends State<CalendarHorizontalCard> {
  final _poster = GlobalKey();
  bool _hovered = false;

  void _open() => _openSubject(_poster, widget.subject, widget.onOpen);

  @override
  Widget build(BuildContext context) {
    final subject = widget.subject;
    final tokens = widget.tokens;
    final title = subject.nameCn.trim().isNotEmpty
        ? subject.nameCn.trim()
        : subject.name.trim();
    final subtitle =
        subject.nameCn.trim().isNotEmpty &&
            subject.name.trim() != subject.nameCn.trim()
        ? subject.name.trim()
        : null;
    final rated = (subject.score ?? 0) > 0;
    final status = tokens.statusColors(
      rated
          ? Color(VelaAccentPalette.amberGold.primaryArgb)
          : tokens.textMutedColor,
    );
    final gradient = CoverGradientSpec.fromTitle(
      title,
      fallbackKey: 'bangumi:${subject.id}',
    );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: VelaTactilePress(
        child: GestureDetector(
          key: ValueKey<String>('stream-calendar-card-${subject.id}'),
          behavior: HitTestBehavior.opaque,
          onTap: _open,
          child: AnimatedContainer(
            duration: workspaceMotionDisabled(context)
                ? Duration.zero
                : const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            height: 132,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _hovered
                  ? tokens.controlHoverFillColor
                  : tokens.surfaceColor,
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
              border: Border.all(
                color: _hovered
                    ? tokens.accentColor.withValues(alpha: 0.42)
                    : tokens.hairlineBorderColor,
              ),
            ),
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 72,
                  height: 108,
                  child: StreamCoverImage(
                    key: _poster,
                    workKey: StreamCoverImage.workKeyFor(subject),
                    cacheWidth: canonicalPosterCacheWidth(
                      MediaQuery.devicePixelRatioOf(context),
                    ),
                    borderRadius: const BorderRadius.all(Radius.circular(12)),
                    url: subject.coverUrl,
                    placeholder: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: <Color>[
                            Color(gradient.startColorArgb),
                            Color(gradient.endColorArgb),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tokens.textPrimaryColor,
                          fontSize: VelaTypographyTokens.title,
                          fontWeight: FontWeight.w700,
                          height: 1.25,
                        ),
                      ),
                      if (subtitle != null) ...<Widget>[
                        const SizedBox(height: 3),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tokens.textSecondaryColor,
                            fontSize: VelaTypographyTokens.caption,
                          ),
                        ),
                      ],
                      const Spacer(),
                      Row(
                        children: <Widget>[
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: status.bg,
                              borderRadius:
                                  VelaVisualTokensFlutterX.badgeRadius,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              child: Text(
                                rated
                                    ? '★ ${subject.score!.toStringAsFixed(1)}'
                                    : (subject.episodeCount != null &&
                                              subject.episodeCount! > 0
                                          ? '共 ${subject.episodeCount} 集'
                                          : '当季热播'),
                                style: TextStyle(
                                  color: status.fg,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                          const Spacer(),
                          if (widget.onToggleFavorite != null)
                            Tooltip(
                              message: widget.isFavorite ? '取消追番' : '追番',
                              child: InkResponse(
                                radius: 16,
                                onTap: widget.onToggleFavorite,
                                child: Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: Icon(
                                    widget.isFavorite
                                        ? Icons.bookmark_rounded
                                        : Icons.bookmark_border_rounded,
                                    size: 18,
                                    color: widget.isFavorite
                                        ? tokens.accentColor
                                        : tokens.textSecondaryColor,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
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

String sectionTitle(StreamDiscoverySection section) => switch (section) {
  StreamDiscoverySection.currentSeason => '本季新番',
  StreamDiscoverySection.calendar => '新番时间表',
  StreamDiscoverySection.popular => '热门作品',
  StreamDiscoverySection.favorites => '追番与收藏',
  StreamDiscoverySection.search => '在线搜索',
};

IconData emptyIcon(StreamDiscoverySection section) => switch (section) {
  StreamDiscoverySection.currentSeason => Icons.auto_awesome_outlined,
  StreamDiscoverySection.calendar => Icons.calendar_today_outlined,
  StreamDiscoverySection.popular => Icons.whatshot_outlined,
  StreamDiscoverySection.favorites => Icons.bookmark_border_rounded,
  StreamDiscoverySection.search => Icons.search_off_rounded,
};
