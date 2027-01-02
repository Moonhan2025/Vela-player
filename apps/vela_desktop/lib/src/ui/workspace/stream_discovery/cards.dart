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

  void _open() => _openSubject(_poster, widget.subject, widget.onOpen);

  @override
  Widget build(BuildContext context) {
    final subject = widget.subject;
    final tokens = widget.tokens;
    final onToggleFavorite = widget.onToggleFavorite;
    final nameCn = subject.nameCn.trim();
    final name = subject.name.trim();
    final title = nameCn.isNotEmpty
        ? nameCn
        : (name.isNotEmpty ? name : '未命名作品');
    final favoriteButton = onToggleFavorite == null
        ? null
        : _DiscoveryFavoriteHeartButton(
            buttonKey: ValueKey<String>(
              'stream-discovery-favorite-${widget.section.name}-${subject.id}',
            ),
            title: title,
            isFavorite: widget.isFavorite,
            tokens: tokens,
            onToggle: onToggleFavorite,
          );
    return Column(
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
    );
  }
}

class _DiscoveryFavoriteHeartButton extends StatefulWidget {
  const _DiscoveryFavoriteHeartButton({
    this.buttonKey,
    required this.title,
    required this.isFavorite,
    required this.tokens,
    required this.onToggle,
  });

  final Key? buttonKey;
  final String title;
  final bool isFavorite;
  final VelaVisualTokens tokens;
  final VoidCallback onToggle;

  @override
  State<_DiscoveryFavoriteHeartButton> createState() =>
      _DiscoveryFavoriteHeartButtonState();
}

class _DiscoveryFavoriteHeartButtonState
    extends State<_DiscoveryFavoriteHeartButton>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  late final AnimationController _bounce = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  late final Animation<double> _scale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(begin: 1.0, end: 1.2)
          .chain(CurveTween(curve: Curves.easeOutCubic)),
      weight: 45,
    ),
    TweenSequenceItem(
      tween: Tween(begin: 1.2, end: 1.0)
          .chain(CurveTween(curve: Curves.easeInCubic)),
      weight: 55,
    ),
  ]).animate(_bounce);

  @override
  void didUpdateWidget(_DiscoveryFavoriteHeartButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isFavorite != widget.isFavorite &&
        !workspaceMotionDisabled(context)) {
      _bounce.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _bounce.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = widget.tokens;
    final fg = tokens.playbackForeground;
    return VelaFocusableButton(
      key: widget.buttonKey,
      label: widget.isFavorite ? '取消追番 ${widget.title}' : '追番 ${widget.title}',
      onActivate: widget.onToggle,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onToggle,
            child: ScaleTransition(
              scale: _scale,
              child: Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: tokens.curtainColor.withValues(
                    alpha: _hovered ? .84 : .68,
                  ),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: fg.withValues(alpha: _hovered ? .34 : .22),
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  widget.isFavorite
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  size: 16,
                  color: widget.isFavorite ? tokens.accentColor : fg,
                ),
              ),
            ),
          ),
        ),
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
    required this.date,
    required this.isToday,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final String label, date;
  final bool isToday;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback? onTap;

  @override
  State<CalendarDayPill> createState() => _CalendarDayPillState();
}

class _CalendarDayPillState extends State<CalendarDayPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final t = widget.tokens;
    final fg = widget.selected ? t.accentTextColor
        : widget.onTap == null ? t.textMutedColor : t.textPrimaryColor;
    return VelaFocusableButton(
      label: '${widget.label}，${widget.date}${widget.isToday ? '，今天' : ''}',
      selected: widget.selected,
      onActivate: widget.onTap,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: widget.onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: _hovered && widget.onTap != null && !widget.selected
                    ? t.controlHoverFillColor : Colors.transparent,
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text(widget.label, style: TextStyle(
                    color: fg, fontSize: 13, height: 1.3,
                    fontWeight: widget.selected ? FontWeight.w700 : FontWeight.w500,
                  )),
                  if (widget.isToday) ...[
                    const SizedBox(width: 4),
                    Icon(Icons.circle, size: 5, color: t.accentTextColor),
                    const SizedBox(width: 3),
                    Text('今天', style: TextStyle(fontSize: 10, color: fg)),
                  ],
                ]),
                const SizedBox(height: 4),
                Text(widget.date, style: TextStyle(color: fg, fontSize: 12, height: 1.3)),
              ]),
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

    final card = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: VelaTactilePress(
        child: GestureDetector(
          key: ValueKey<String>('stream-calendar-card-${subject.id}'),
          excludeFromSemantics: true,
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
                            _DiscoveryFavoriteHeartButton(
                              buttonKey: ValueKey<String>(
                                'stream-discovery-favorite-calendar-${subject.id}',
                              ),
                              title: title,
                              isFavorite: widget.isFavorite,
                              tokens: tokens,
                              onToggle: widget.onToggleFavorite!,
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
    return VelaFocusableButton(
      key: ValueKey(subject.id),
      onActivate: _open,
      child: card,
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
