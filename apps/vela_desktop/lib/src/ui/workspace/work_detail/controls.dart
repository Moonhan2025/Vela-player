import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../stream_cover_image.dart';
import '../offline_metadata_notice.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';

import 'models.dart';
import 'selection.dart';

abstract class WorkControlsState extends WorkSelectionState {
  final _selectedSourceIcon = GlobalKey();
  final heroMenuIcon = GlobalKey();

  @override
  Future<void> handleAddPlaySource() => _addSource(_selectedSourceIcon);

  Future<void> addSourceFromHero() => _addSource(heroMenuIcon);

  Future<void> _addSource(GlobalKey<State<StatefulWidget>> origin) async {
    if (handlingImport || selectedChapter == null || widget.onAddPlaySource == null) return;
    final model = widget.model;
    final chapter = selectedChapterKey;
    await super.handleAddPlaySource();
    // The owner restores the selection and scroll position before focus returns.
    if (!mounted || localNotice == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || handlingImport || activePlayPhaseForWork != null ||
          widget.model.workId != model.workId || widget.model.generation != model.generation ||
          widget.model.challenge != null || selectedChapterKey != chapter ||
          !TickerMode.valuesOf(context).enabled || ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final target = origin.currentContext;
      if (target == null) return;
      final node = Focus.maybeOf(target);
      if (node != null && node.canRequestFocus) node.requestFocus();
    });
  }

  Widget buildSourceButton(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool grid,
  }) {
    final size = grid ? 26.0 : 32.0;
    final selected = chapter.chapterKey == selectedChapterKey;
    final source = selected ? resolveSelection(chapter)?.source : null;
    return Semantics(
      selected: selected,
      value: selected ? source?.displayName ?? '暂无可用来源' : null,
      child: Builder(builder: (trigger) => IconButton(
        key: ValueKey('work-detail-chapter-more-${chapter.chapterKey}'),
        iconSize: grid ? 16 : 18,
        padding: EdgeInsets.zero,
        constraints: BoxConstraints(minWidth: size, minHeight: size),
        onPressed: handlingImport ? null : () {
          final box = trigger.findRenderObject() as RenderBox;
          openSourcePicker(
            chapter,
            anchor: box.localToGlobal(box.size.center(Offset.zero)),
          );
        },
        icon: Icon(
          Icons.more_horiz_rounded,
          key: selected ? _selectedSourceIcon : null,
          color: grid ? tokens.playbackForeground : tokens.iconSecondaryColor,
          semanticLabel: '选择来源与线路',
        ),
      )),
    );
  }

  Widget buildMiddleControlBar(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    final tabs = _segments(
      tokens, 'tab', 368, sectionTab, WorkDetailSectionTab.values, (tab) => tab.label,
      (tab) {
        if (sectionTab == tab) return;
        setState(() => sectionTab = tab);
        if (tab == WorkDetailSectionTab.relations) widget.onShowRelations?.call();
      },
    );
    final filters = Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        _segments(
          tokens, 'mode', 230, model.sourceMode, WorkSourceMode.values, (mode) => mode.label,
          widget.onSourceModeChanged,
        ),
        const SizedBox(width: 4),
        Container(
          decoration: BoxDecoration(
            color: tokens.insetSurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              IconButton(
                key: const ValueKey<String>('work-detail-view-grid'),
                isSelected: episodeGridView,
                iconSize: 16,
                constraints: const BoxConstraints(
                  minWidth: 32,
                  minHeight: 30,
                ),
                padding: EdgeInsets.zero,
                style: _viewStyle(tokens, episodeGridView),
                onPressed: () {
                  if (!episodeGridView) {
                    setState(() => episodeGridView = true);
                  }
                },
                icon: const Icon(Icons.grid_view_rounded, semanticLabel: '网格视图'),
              ),
              IconButton(
                key: const ValueKey<String>('work-detail-view-list'),
                isSelected: !episodeGridView,
                iconSize: 16,
                constraints: const BoxConstraints(
                  minWidth: 32,
                  minHeight: 30,
                ),
                padding: EdgeInsets.zero,
                style: _viewStyle(tokens, !episodeGridView),
                onPressed: () {
                  if (episodeGridView) {
                    setState(() => episodeGridView = false);
                  }
                },
                icon: const Icon(Icons.view_list_rounded, semanticLabel: '列表视图'),
              ),
            ],
          ),
        ),
      ],
    );
    final episodes = sectionTab == WorkDetailSectionTab.episodes;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tokens.hairlineBorderColor)),
      ),
      child: LayoutBuilder(builder: (context, constraints) {
        final stacked = constraints.maxWidth < 756;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              SizedBox(width: (constraints.maxWidth - (constraints.maxWidth >= 380 ? 102 : 48)).clamp(0.0, 368.0), child: tabs),
              const SizedBox(width: 12),
              Expanded(
                child: model.isLoading || hasTemporaryDirectory(model)
                    ? _directoryStatus(tokens, model) : const SizedBox.shrink(),
              ),
              if (episodes && !stacked) ...[const SizedBox(width: 12), filters],
            ]),
            if (episodes && stacked) ...[const SizedBox(height: 10), filters],
          ],
        );
      }),
    );
  }

  ButtonStyle _viewStyle(VelaVisualTokens tokens, bool selected) => IconButton.styleFrom(
    foregroundColor: selected ? tokens.accentTextColor : tokens.iconSecondaryColor,
    backgroundColor: selected ? tokens.controlActiveFillColor : null,
    shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
  );

  Widget _segments<T extends Enum>(
    VelaVisualTokens tokens,
    String group,
    double width,
    T selected,
    List<T> values,
    String Function(T) label,
    ValueChanged<T>? onSelect,
  ) => Container(
    key: ValueKey('work-detail-$group-group'),
    width: width,
    padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(
      color: tokens.controlFillColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
    ),
    child: Stack(
      children: [
        Positioned.fill(child: buildSectionIndicator(selected.index, values.length)),
        Row(
          children: [
            for (final item in values)
              Expanded(
                child: Semantics(
                  selected: item == selected,
                  enabled: onSelect != null,
                  button: true,
                  child: InkWell(
                    key: ValueKey('work-detail-$group-${item.name}'),
                    onTap: onSelect == null ? null : () => onSelect(item),
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 7),
                      child: Text(
                        label(item),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: item == selected ? tokens.textPrimaryColor : tokens.textSecondaryColor,
                          fontSize: VelaTypographyTokens.body,
                          fontWeight: item == selected ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    ),
  );

  Widget buildChallengeOverlay(
    VelaVisualTokens tokens,
    WorkChallengeViewData challenge,
  ) {
    return ColoredBox(
      color: tokens.scrimColor.withValues(alpha: 0.58),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            key: const ValueKey<String>('work-detail-challenge-dialog'),
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
            decoration: BoxDecoration(
              color: tokens.surfaceColor,
              borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '需要手动验证',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  challenge.message,
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '请点击下方按钮打开独立验证窗口，完成验证后将自动继续播放。',
                  style: controlCenterSecondaryText.copyWith(
                    color: tokens.textSecondaryColor,
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    TextButton(
                      key: const ValueKey<String>(
                        'work-detail-cancel-challenge',
                      ),
                      onPressed: widget.onCancelChallenge,
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey<String>(
                        'work-detail-open-challenge-window',
                      ),
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.actionAccentColor,
                        foregroundColor: tokens.onActionAccentColor,
                      ),
                      onPressed: widget.onOpenChallengeWindow,
                      child: const Text('打开验证窗口'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget buildEmptyChapters(VelaVisualTokens tokens) => Container(
    padding: const EdgeInsets.all(20),
    decoration: BoxDecoration(
      color: tokens.insetSurfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      border: Border.all(color: tokens.hairlineBorderColor),
    ),
    child: Text('当前季度暂无可显示的章节。', style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
  );

  Widget buildChapterPlaceholder(VelaVisualTokens tokens, bool grid) => Container(
    height: grid ? null : 56,
    margin: grid ? null : const EdgeInsets.only(bottom: 4),
    decoration: BoxDecoration(
      color: tokens.insetSurfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
    ),
  );

  bool hasTemporaryDirectory(WorkDetailViewModel model) =>
      !model.isLoading && model.failureMessage != null &&
      model.allChapters.any((c) => c.chapterKey.startsWith('provisional:'));

  Widget _directoryStatus(VelaVisualTokens tokens, WorkDetailViewModel model) {
    final loading = model.isLoading;
    final message = loading ? model.loadingStageLabel ?? '正在加载…' : model.failureMessage!;
    final action = loading ? widget.onCancelLoading : widget.onRetryLoading;
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxWidth < 90;
      final button = IconButton(
        key: ValueKey(loading ? 'work-detail-cancel-loading' : 'work-detail-retry'),
        onPressed: action,
        iconSize: 16,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 30, height: 30),
        style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
        icon: Icon(
          action == null
              ? Icons.info_outline_rounded
              : loading
              ? Icons.close_rounded
              : Icons.refresh_rounded,
          semanticLabel: action == null ? null : (loading ? '取消加载' : '重试'),
        ),
      );
      final tooltip = compact ? message : action == null || loading ? '' : '重试';
      return Row(
        children: [
          if (!compact && loading && model.loadingProgress != null) ...[
            SizedBox.square(dimension: 12, child: CircularProgressIndicator(
              value: model.loadingProgress, strokeWidth: 2, color: tokens.actionAccentColor,
            )),
            const SizedBox(width: 6),
          ],
          if (!compact) ...[
            Flexible(
              child: Text(message, overflow: TextOverflow.ellipsis, maxLines: 1,
                  style: TextStyle(fontSize: 12, color: tokens.textSecondaryColor)),
            ),
            const SizedBox(width: 6),
          ],
          tooltip.isEmpty ? button : Tooltip(message: tooltip, child: button),
        ],
      );
    });
  }

  Widget buildFailureCard(VelaVisualTokens tokens, WorkDetailViewModel model) {
    final temporary = model.allChapters.any(
      (c) => c.chapterKey.startsWith('provisional:'),
    );
    final color = temporary ? tokens.accentTextColor : kControlCenterDanger;
    return Container(
      key: const ValueKey<String>('work-detail-failure'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            temporary
                ? Icons.info_outline_rounded
                : Icons.error_outline_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              model.failureMessage!,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
          if (widget.onRetryLoading != null)
            TextButton(
              key: const ValueKey<String>('work-detail-retry'),
              onPressed: widget.onRetryLoading,
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  (File, String)? recoveredPoster;

  String posterAddress(WorkDetailViewModel poster) {
    final detail = poster.subjectDetail?.coverUrl?.trim();
    if (detail != null && detail.isNotEmpty) return detail;
    final url = poster.posterUrl?.trim();
    if (url != null && url.isNotEmpty) return url;
    // The offline projection normally omits the URL on cache hits. Keep an
    // online repair path if the cached file is missing or fails to decode.
    final scope = OfflineMetadataScope.of(context);
    if (poster.posterFile == null || scope == null || scope.session.phase != ConnectionPhase.online) return '';
    final snapshot = scope.workId == poster.workId ? scope.session.home?.cover?.trim() : null;
    if (snapshot != null && snapshot.isNotEmpty) return snapshot;
    final original = widget.model.subjectDetail?.coverUrl?.trim();
    return original?.isNotEmpty == true ? original! : widget.model.posterUrl?.trim() ?? '';
  }

  Widget buildPoster(WorkDetailViewModel model, VelaVisualTokens tokens) {
    final cacheWidth = canonicalPosterCacheWidth(
      MediaQuery.devicePixelRatioOf(context),
    );
    final file = model.posterFile ?? model.fallbackThumbnailFile;
    final spec = model.gradientPlaceholder;
    final fallback = _posterFallback(spec, tokens);
    final posterUrl = posterAddress(model);
    Widget remotePoster() => posterUrl.isEmpty ? fallback : StreamCoverImage(
      url: posterUrl,
      workKey: model.workId,
      cacheWidth: cacheWidth,
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      gaplessPlayback: false,
      borderRadius: VelaVisualTokensFlutterX.posterRadius,
      onDecoded: (image) {
        if (mounted && widget.model.workId == model.workId &&
            widget.model.generation == model.generation && recoveredPoster != (image, posterUrl)) {
          setState(() => recoveredPoster = (image, posterUrl));
        }
      },
      placeholder: fallback,
    );
    if (file != null) {
      return Image(
        image: canonicalPosterFileProvider(FileImage(file), cacheWidth),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => remotePoster(),
      );
    }
    return remotePoster();
  }

  Widget _posterFallback(CoverGradientSpec? spec, VelaVisualTokens tokens) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: spec != null
              ? <Color>[Color(spec.startColorArgb), Color(spec.endColorArgb)]
              : <Color>[tokens.insetSurfaceColor, tokens.surfaceColor],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          color: tokens.textDisabledColor,
          size: 28,
        ),
      ),
    );
  }
}
