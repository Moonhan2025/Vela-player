import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../media/local_file_media_source_provider.dart';
import '../media/recent_thumb_cache.dart';
import '../playback/win32_plan_b_surface_host.dart';
import 'appearance_tokens_ext.dart';
import 'home_cover_transition_overlay.dart';
import 'home_matrix_background.dart';
import 'vela_brand_mark.dart';

const String kEmptyStageHomeSubtitle = '拖放本地番剧、字幕或弹幕开始播放';

/// Opaque `#0D0D0D` empty home page obeying ADR-001's zero-bleed-through guard.
class EmptyStageHome extends StatelessWidget {
  const EmptyStageHome({
    super.key,
    required this.controller,
    this.thumbnails = const {},
    this.onOpenControlCenter,
    this.brandMarkKey,
    this.hideBrandMark = false,
    this.backgroundTexture = HomeBackgroundTexture.precisionGrid,
    this.fileDragHoverListenable,
    this.appearancePreferences = AppearancePreferences.defaults,
    this.ambientTintArgb,
  });

  final VelaPlayerController controller;

  final Map<String, File> thumbnails;
  final VoidCallback? onOpenControlCenter;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;
  final HomeBackgroundTexture backgroundTexture;
  final ValueListenable<FileDragHoverState>? fileDragHoverListenable;
  final AppearancePreferences appearancePreferences;
  final ValueListenable<int?>? ambientTintArgb;

  @override
  Widget build(BuildContext context) {
    final shelf = controller.homeShelf;
    final recent = shelf.entries;
    final inheritedScope =
        context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
    final tokens = inheritedScope?.tokens ??
        VelaVisualTokens.fromPreferences(
          appearancePreferences,
          runtimePreferences: controller.runtimePreferencesListenable.value,
        );
    final oled = tokens.oledPureBlack || appearancePreferences.oledPureBlack;
    final tint = appearancePreferences.effectiveHomeAmbientTint
        ? ambientTintArgb
        : null;

    final host = controller.playerBackend.surfaceHost;
    final hover = fileDragHoverListenable ??
        (host is Win32PlanBSurfaceHost ? host.fileDragHoverListenable : null);

    Widget buildHeroCard(bool isDragging) => _HeroDropCard(
      controller: controller,
      onOpenControlCenter: onOpenControlCenter,
      brandMarkKey: brandMarkKey,
      hideBrandMark: hideBrandMark,
      isDragging: isDragging,
    );

    final foreground = Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 36, vertical: 28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 840),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (hover == null)
                buildHeroCard(false)
              else
                ValueListenableBuilder<FileDragHoverState>(
                  valueListenable: hover,
                  builder: (context, state, _) =>
                      buildHeroCard(state.isDragging),
                ),
              const SizedBox(height: 24),
              _RecentWatchSection(
                entries: recent,
                thumbnails: thumbnails,
                onOpen: (e) => unawaited(controller.openRecentEntry(e)),
                onRemove: (e) =>
                    unawaited(controller.removeRecentEntry(e.locator)),
              ),
            ],
          ),
        ),
      ),
    );

    final mask = ColoredBox(
      key: const ValueKey<String>('empty-stage-mask'),
      color: oled ? const Color(0xFF000000) : tokens.stageMaskColor,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          // Subtle ambient glow strictly layered over the opaque #0D0D0D base.
          if (!oled)
            if (tint != null)
              ValueListenableBuilder<int?>(
                valueListenable: tint,
                builder: (context, argb, _) => _buildGlow(tokens, argb),
              )
            else
              _buildGlow(tokens, null),
          if (!oled &&
              backgroundTexture == HomeBackgroundTexture.precisionGrid)
            HomeMatrixBackground(
              ambientTintArgb: tint,
              child: foreground,
            )
          else
            foreground,
        ],
      ),
    );
    return inheritedScope == null
        ? VelaAppearanceScope(tokens: tokens, child: mask)
        : mask;
  }

  Widget _buildGlow(VelaVisualTokens tokens, int? argb) {
    final tint = argb == null ? null : Color(argb);
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(-0.7, -0.75),
              radius: 1.1,
              colors: <Color>[
                tint?.withAlpha(0x1E) ?? tokens.accentColor.withAlpha(0x22),
                const Color(0x000D0D0D),
              ],
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(0.75, 0.7),
              radius: 1.15,
              colors: <Color>[
                tint?.withAlpha(0x14) ?? tokens.accentSoftColor.withAlpha(0x16),
                const Color(0x000D0D0D),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _HeroDropCard extends StatelessWidget {
  const _HeroDropCard({
    required this.controller,
    required this.brandMarkKey,
    required this.hideBrandMark,
    this.onOpenControlCenter,
    required this.isDragging,
  });

  final VelaPlayerController controller;
  final bool isDragging;
  final VoidCallback? onOpenControlCenter;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return Container(
      padding: const EdgeInsets.all(26),
      decoration: BoxDecoration(
        color: const Color(0xFF14161D),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isDragging ? accent : const Color(0x1EFFFFFF),
        ),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x55000000),
            blurRadius: 28,
            offset: Offset(0, 14),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Opacity(
                opacity: hideBrandMark ? 0 : 1,
                child: VelaBrandMark(key: brandMarkKey, showAmbientGlow: true),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const Text(
                      'Vela',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.display,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (isDragging || kEmptyStageHomeSubtitle != '') ...[
                      const SizedBox(height: 4),
                      Text(
                        isDragging ? '松开立即播放' : kEmptyStageHomeSubtitle,
                        style: TextStyle(
                          color: isDragging ? accent : Colors.white60,
                          fontSize: VelaTypographyTokens.body,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: isDragging
                      ? <BoxShadow>[
                          BoxShadow(color: accent.withAlpha(0x66), blurRadius: 8),
                        ]
                      : null,
                ),
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 14,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: controller.busy
                      ? null
                      : () => unawaited(controller.pickAndOpenLocalVideo()),
                  icon: const Icon(Icons.folder_open_rounded, size: 18),
                  label: const Text(
                    '打开本地视频',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              if (onOpenControlCenter != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>('empty-open-control-center'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Color(0x33FFFFFF)),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 14,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: onOpenControlCenter,
                  icon: const Icon(Icons.tune_rounded, size: 18),
                  label: const Text(
                    '控制中心',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
            ],
          ),
          if (controller.initError != null) ...<Widget>[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0x33FF5252),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0x66FF5252)),
              ),
              child: Text(
                controller.initError!,
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RecentWatchSection extends StatelessWidget {
  const _RecentWatchSection({
    required this.entries,
    required this.thumbnails,
    required this.onOpen,
    required this.onRemove,
  });

  final List<RecentWatchEntry> entries;
  final Map<String, File> thumbnails;
  final ValueChanged<RecentWatchEntry> onOpen;
  final ValueChanged<RecentWatchEntry> onRemove;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(Icons.history_rounded, size: 16, color: tokens.accentColor),
            const SizedBox(width: 8),
            const Text(
              '最近观看',
              style: TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${entries.length}',
              style: const TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (entries.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: const Color(0xFF111318),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0x14FFFFFF)),
            ),
            child: const Text(
              '暂无观看记录',
              style: TextStyle(color: Colors.white38, fontSize: 12.5),
            ),
          )
        else
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = 12.0;
              final width = constraints.maxWidth;
              final columns = ((width + gap) ~/ (176 + gap)).clamp(1, 4);
              final cardWidth = (width - gap * (columns - 1)) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: <Widget>[
                  for (final entry in entries.take(RecentThumbCache.homeEntryLimit))
                    SizedBox(
                      key: ValueKey(entry.locator),
                      width: cardWidth,
                      child: _RecentCard(
                        entry: entry,
                        thumbnail: thumbnails[entry.thumbnailKey],
                        bangumiCover: thumbnails['bgm_${entry.bangumiCoverKey}'],
                        onTap: () => onOpen(entry),
                        onDelete: () => onRemove(entry),
                      ),
                    ),
                ],
              );
            },
          ),
      ],
    );
  }
}

class _RecentCard extends StatefulWidget {
  const _RecentCard({
    required this.entry,
    required this.thumbnail,
    required this.bangumiCover,
    required this.onTap,
    required this.onDelete,
  });

  final RecentWatchEntry entry;
  final File? thumbnail;
  final File? bangumiCover;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_RecentCard> createState() => _RecentCardState();
}

class _RecentCardState extends State<_RecentCard> {
  final GlobalKey _coverKey = GlobalKey();
  bool _hovered = false;

  void _handleTap() {
    final tokens = VelaAppearanceScope.of(context);
    final overlay = tokens.reduceMotion ? null : Overlay.maybeOf(context);
    Rect? sourceRect;
    if (overlay != null) {
      final coverBox =
          _coverKey.currentContext?.findRenderObject() as RenderBox?;
      final overlayBox = overlay.context.findRenderObject() as RenderBox?;
      if (coverBox != null && coverBox.attached && coverBox.hasSize) {
        final origin = coverBox.localToGlobal(
          Offset.zero,
          ancestor: overlayBox,
        );
        sourceRect = origin & coverBox.size;
      }
    }
    widget.onTap();
    if (overlay != null && sourceRect != null && !sourceRect.isEmpty) {
      HomeCoverTransitionOverlay.show(
        overlay: overlay,
        sourceRect: sourceRect,
        coverFile: widget.bangumiCover ?? widget.thumbnail,
        alignTopCenter: widget.bangumiCover != null,
        accentColor: tokens.accentColor,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final tokens = VelaAppearanceScope.of(context);
    final episode = entry.titleClaims.episodeNumber;
    final thumbnail = widget.thumbnail;
    final bangumiCover = widget.bangumiCover;
    const placeholder = ColoredBox(
      key: ValueKey<String>('recent-cover-placeholder'),
      color: Color(0xFF1B1D23),
      child: Center(
        child: Icon(Icons.movie_outlined, color: Colors.white24),
      ),
    );
    final fallback = thumbnail == null
        ? placeholder
        : Image.file(
            thumbnail,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => placeholder,
          );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: _handleTap,
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0xFF1B1F2A) : const Color(0xFF14161D),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _hovered
                  ? tokens.accentColor.withAlpha(0x88)
                  : const Color(0x18FFFFFF),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              AspectRatio(
                key: _coverKey,
                aspectRatio: 16 / 9,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: bangumiCover == null
                      ? fallback
                      : Image.file(
                          bangumiCover,
                          fit: BoxFit.cover,
                          alignment: Alignment.topCenter,
                          errorBuilder: (_, _, _) => fallback,
                        ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      entry.homeTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (_hovered)
                    GestureDetector(
                      onTap: widget.onDelete,
                      child: const Icon(
                        Icons.close_rounded,
                        size: 15,
                        color: Colors.white54,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                [
                  if (episode != null) '第 $episode 集',
                  '${_formatClock(entry.lastPosition)} / ${_formatClock(entry.duration)}',
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white54, fontSize: 11.5),
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: entry.progress,
                  minHeight: 3,
                  backgroundColor: Colors.white12,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    tokens.accentColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _formatClock(Duration d) {
    if (d <= Duration.zero) return '00:00';
    final totalSec = d.inSeconds;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}
