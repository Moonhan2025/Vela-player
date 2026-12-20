// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../workspace_transition.dart';
import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart';
import '../../../quality/network_settings.dart';
import '../../../quality/network_acceleration_policy.dart';
import '../../../media/local_library/library_cover_resolver.dart';
import '../../../media/stream_cover_cache.dart';
import '../stream_cover_image.dart';

import 'models.dart';

class SectionTabButton extends StatelessWidget {
  const SectionTabButton({
    super.key,
    required this.section,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final StreamDiscoverySection section;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return VelaFocusableButton(
      key: ValueKey<String>('stream-discovery-tab-${section.name}'),
      label: section.label,
      selected: selected,
      onActivate: onTap,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: AnimatedContainer(
              duration: tokens.effectiveDuration(
                const Duration(milliseconds: 140),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
              decoration: BoxDecoration(
                color: selected
                    ? tokens.accentColor.withValues(alpha: 0.20)
                    : tokens.insetSurfaceColor,
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(
                  color: selected
                      ? tokens.accentColor.withValues(alpha: 0.72)
                      : tokens.hairlineBorderColor,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    _sectionIcon(section),
                    size: 15,
                    color: selected ? tokens.accentSoftColor : Colors.white54,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    section.label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      color: selected ? Colors.white : Colors.white70,
                      fontSize: VelaTypographyTokens.label,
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
  bool _hovered = false;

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
                            ? tokens.accentColor.withValues(alpha: 0.90)
                            : const Color(0xA60D0F14),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isFavorite
                              ? tokens.accentColor
                              : Colors.white.withValues(alpha: 0.18),
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        isFavorite
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_border_rounded,
                        size: 16,
                        color: isFavorite ? tokens.onAccentColor : Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
    const posterRadius = BorderRadius.all(Radius.circular(14));
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          AnimatedContainer(
            duration: workspaceMotionDisabled(context)
                ? Duration.zero
                : const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            transform: Matrix4.translationValues(
              0,
              _hovered && !workspaceMotionDisabled(context) ? -2 : 0,
              0,
            ),
            decoration: BoxDecoration(
              borderRadius: posterRadius,
              border: Border.all(
                color: _hovered
                    ? tokens.accentColor.withValues(alpha: 0.48)
                    : Colors.transparent,
                width: 1.2,
              ),
            ),
            child: ClipRRect(
              borderRadius: posterRadius,
              child: AspectRatio(
                aspectRatio: 3 / 4,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    VelaFocusableButton(
                      key: ValueKey<String>(
                        'stream-discovery-subject-${widget.section.name}-${subject.id}',
                      ),
                      label: '查看作品：$title',
                      onActivate: widget.onOpen,
                      child: ExcludeSemantics(
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onOpen,
                            child: _SubjectCover(coverUrl: subject.coverUrl),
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
          ),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onOpen,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 8, 2, 0),
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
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
  const _SubjectCover({required this.coverUrl});

  final String? coverUrl;

  @override
  Widget build(BuildContext context) {
    const placeholder = ColoredBox(
      color: Color(0xFF1B1D23),
      child: Center(
        child: Icon(Icons.movie_outlined, color: Colors.white24, size: 28),
      ),
    );
    final url = _cover(streamDiscoveryCoverUrl(coverUrl)) ?? '';
    if (url.isEmpty) return placeholder;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 160.0;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final cacheWidth = (width * dpr).round().clamp(400, 720);
        return StreamCoverImage(
          url: url,
          cacheWidth: cacheWidth,
          fit: BoxFit.cover,
          alignment: Alignment.topCenter,
          gaplessPlayback: true,
          placeholder: placeholder,
        );
      },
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
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
          decoration: BoxDecoration(
            color: selected
                ? tokens.accentColor.withValues(alpha: 0.22)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white60,
              fontSize: VelaTypographyTokens.caption,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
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
        : (_hovered
              ? Colors.white.withValues(alpha: 0.08)
              : tokens.surfaceColor);
    final fg = widget.selected
        ? tokens.onAccentColor
        : (widget.isToday ? tokens.accentColor : Colors.white70);
    return MouseRegion(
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
                    color: widget.selected
                        ? tokens.onAccentColor.withValues(alpha: 0.85)
                        : tokens.accentColor,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(width: 6),
              Text(
                '${widget.count}',
                style: TextStyle(
                  color: widget.selected
                      ? tokens.onAccentColor.withValues(alpha: 0.78)
                      : Colors.white38,
                  fontSize: VelaTypographyTokens.caption,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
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
  bool _hovered = false;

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
    final gradient = CoverGradientSpec.fromTitle(
      title,
      fallbackKey: 'bangumi:${subject.id}',
    );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: ValueKey<String>('stream-calendar-card-${subject.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpen,
        child: AnimatedContainer(
          duration: workspaceMotionDisabled(context)
              ? Duration.zero
              : const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          transform: Matrix4.translationValues(
            0,
            _hovered && !workspaceMotionDisabled(context) ? -2 : 0,
            0,
          ),
          height: 132,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: _hovered
                ? Colors.white.withValues(alpha: 0.06)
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
              ClipRRect(
                borderRadius: const BorderRadius.all(Radius.circular(12)),
                child: SizedBox(
                  width: 82,
                  height: 112,
                  child: StreamCoverImage(
                    url: _cover(subject.coverUrl),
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
                      style: const TextStyle(
                        color: Colors.white,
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
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ],
                    const Spacer(),
                    Row(
                      children: <Widget>[
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: subject.score != null && subject.score! > 0
                                ? const Color(0x26FFCA61)
                                : Colors.white.withValues(alpha: 0.07),
                            borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 3,
                            ),
                            child: Text(
                              subject.score != null && subject.score! > 0
                                  ? '★ ${subject.score!.toStringAsFixed(1)}'
                                  : (subject.episodeCount != null &&
                                            subject.episodeCount! > 0
                                        ? '共 ${subject.episodeCount} 集'
                                        : '当季热播'),
                              style: TextStyle(
                                color:
                                    subject.score != null && subject.score! > 0
                                    ? const Color(0xFFFFCA61)
                                    : Colors.white70,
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
                                      : Colors.white54,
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

IconData _sectionIcon(StreamDiscoverySection section) => switch (section) {
  StreamDiscoverySection.currentSeason => Icons.auto_awesome_rounded,
  StreamDiscoverySection.calendar => Icons.calendar_month_rounded,
  StreamDiscoverySection.popular => Icons.local_fire_department_rounded,
  StreamDiscoverySection.favorites => Icons.bookmark_rounded,
  StreamDiscoverySection.search => Icons.search_rounded,
};

IconData emptyIcon(StreamDiscoverySection section) => switch (section) {
  StreamDiscoverySection.currentSeason => Icons.auto_awesome_outlined,
  StreamDiscoverySection.calendar => Icons.calendar_today_outlined,
  StreamDiscoverySection.popular => Icons.whatshot_outlined,
  StreamDiscoverySection.favorites => Icons.bookmark_border_rounded,
  StreamDiscoverySection.search => Icons.search_off_rounded,
};

String? _cover(String? url) =>
    NetworkAccelerationPolicy(VelaNetworkSettingsStore.instance.value).cover(url);
