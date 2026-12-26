// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart';

import '../../control_center/network_settings_pane.dart';
import '../offline_metadata_notice.dart';
import '../stream_workspace/navigation.dart';
import 'cards.dart';
import 'models.dart';
import 'requests.dart';
import 'results.dart';

class StreamDiscoveryView extends StatefulWidget {
  const StreamDiscoveryView({
    super.key,
    required this.onOpenSubject,
    required this.onManageSources,
    this.onBack,
    this.loadCurrentSeason,
    this.loadCalendar,
    this.loadPopular,
    this.loadFavorites,
    this.loadSearch,
    this.fallbackSourceCount,
    this.onFallbackSearch,
    this.favoriteIds = const <int>{},
    this.onToggleFavorite,
    this.hasConfiguredSources = false,
    this.initialSection = StreamDiscoverySection.currentSeason,
    this.initialSearchQuery,
    this.pageSize = 20,
  });

  final ValueChanged<BangumiSubjectCandidate> onOpenSubject;
  final VoidCallback onManageSources;
  final VoidCallback? onBack;
  final StreamDiscoveryPageLoader? loadCurrentSeason;
  final StreamDiscoveryPageLoader? loadCalendar;
  final StreamDiscoveryPageLoader? loadPopular;
  final StreamDiscoveryPageLoader? loadFavorites;
  final StreamDiscoveryPageLoader? loadSearch;
  final Set<int> favoriteIds;
  final ValueChanged<BangumiSubjectCandidate>? onToggleFavorite;
  final bool hasConfiguredSources;
  final StreamDiscoverySection initialSection;
  final String? initialSearchQuery;
  final int pageSize;
  final int? fallbackSourceCount;
  final ValueChanged<String>? onFallbackSearch;

  @override
  State<StreamDiscoveryView> createState() => _StreamDiscoveryViewState();
}

class _StreamDiscoveryViewState extends DiscoveryResultsState {
  @override
  Widget build(BuildContext context) {
    final scope = OfflineMetadataScope.of(context);
    if (TickerMode.valuesOf(context).enabled) {
      final query = scope?.takeQuery?.call();
      if (query != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !TickerMode.valuesOf(context).enabled) return;
          selectSection(StreamDiscoverySection.search);
          searchController.text = query;
          final workspace = context.findAncestorStateOfType<StreamNavigationState>();
          (widget.onFallbackSearch ?? workspace?.searchSources)?.call(query);
        });
      }
    }
    final tokens = VelaAppearanceScope.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 600;
    final horizontalPad = width >= 1600 ? 36.0 : (compact ? 16.0 : 28.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildHeader(tokens, compact: compact, horizontalPad: horizontalPad),
        if (sections.values.any((state) => state.offline))
          Padding(
            padding: EdgeInsets.symmetric(horizontal: horizontalPad),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    sections.values.any(
                          (state) =>
                              state.offline &&
                              !state.stale &&
                              (state.items.isNotEmpty ||
                                  state.calendarDays.isNotEmpty),
                        )
                        ? '${sections.values.where((s) => s.offline).firstOrNull?.outage ?? '暂时无法连接 Bangumi'}，已切换到离线放送表 · bangumi-data'
                        : sections.values.where((s) => s.offline).firstOrNull?.outage ??
                              '暂时无法连接 Bangumi，仍可搜索播放来源和本地番剧库',
                  ),
                ),
                TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (ctx) => Dialog(
                      child: SizedBox(
                        width: 680,
                        child: Column(
                          children: [
                            Align(
                              alignment: Alignment.centerRight,
                              child: CloseButton(
                                onPressed: () => Navigator.pop(ctx),
                              ),
                            ),
                            const Expanded(child: NetworkSettingsPane()),
                          ],
                        ),
                      ),
                    ),
                  ),
                  child: const Text('前往网络设置'),
                ),
              ],
            ),
          ),
        if (!widget.hasConfiguredSources)
          _buildNoSourcesBanner(tokens, horizontalPad),
        _buildTabBar(tokens, horizontalPad),
        const SizedBox(height: 4),
        Expanded(
          child: IndexedStack(
            index: active.index,
            children: <Widget>[
              for (final section in StreamDiscoverySection.values)
                _buildSection(section, tokens, horizontalPad),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(
    VelaVisualTokens tokens, {
    required bool compact,
    required double horizontalPad,
  }) {
    final onBack = widget.onBack;
    final backButton = onBack == null
        ? null
        : VelaFocusableButton(
            key: const ValueKey<String>('stream-discovery-back'),
            label: '返回',
            onActivate: onBack,
            child: ExcludeSemantics(
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onBack,
                  child: Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: tokens.insetSurfaceColor,
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                      border: Border.all(color: tokens.hairlineBorderColor),
                    ),
                    child: const Icon(
                      Icons.arrow_back_rounded,
                      size: 19,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ),
            ),
          );
    final manageButton = OutlinedButton.icon(
      key: const ValueKey<String>('stream-discovery-manage-sources'),
      style: OutlinedButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: 0.04),
        foregroundColor: Colors.white70,
        side: BorderSide(color: tokens.hairlineBorderColor),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: const StadiumBorder(),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      ),
      onPressed: widget.onManageSources,
      icon: const Icon(Icons.add_rounded, size: 16, color: Colors.white70),
      label: const Text('添加播放来源'),
    );
    final titleBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: const <Widget>[
        Text(
          '发现',
          style: TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        SizedBox(height: 3),
        Text(
          '按需浏览当季、日历与热门，搜索并收藏作品',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white54,
            fontSize: VelaTypographyTokens.label,
            height: 1.35,
          ),
        ),
      ],
    );
    if (compact) {
      return Padding(
        padding: EdgeInsets.fromLTRB(horizontalPad, 12, horizontalPad, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                if (backButton != null) ...<Widget>[
                  backButton,
                  const SizedBox(width: 10),
                ],
                Expanded(child: titleBlock),
              ],
            ),
            const SizedBox(height: 10),
            manageButton,
          ],
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 20, horizontalPad, 12),
      child: Row(
        children: <Widget>[
          if (backButton != null) ...<Widget>[
            backButton,
            const SizedBox(width: 12),
          ],
          Expanded(child: titleBlock),
          const SizedBox(width: 12),
          manageButton,
        ],
      ),
    );
  }

  Widget _buildNoSourcesBanner(VelaVisualTokens tokens, double horizontalPad) {
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 10),
      child: Container(
        key: const ValueKey<String>('stream-discovery-no-sources-banner'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: tokens.accentColor.withValues(alpha: 0.10),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: tokens.accentColor.withValues(alpha: 0.32)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.info_outline_rounded,
              size: 16,
              color: tokens.accentSoftColor,
            ),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '尚未配置播放来源。仍可浏览发现、在线搜索、查看作品与收藏；添加来源后即可播放本地或远程媒体。',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: VelaTypographyTokens.label,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTabBar(VelaVisualTokens tokens, double horizontalPad) {
    final values = StreamDiscoverySection.values;
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            for (var i = 0; i < values.length; i++) ...<Widget>[
              SectionTabButton(
                section: values[i],
                selected: active == values[i],
                tokens: tokens,
                onTap: () => selectSection(values[i]),
              ),
              if (i != values.length - 1) const SizedBox(width: 8),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSection(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
    double horizontalPad,
  ) {
    final state = sections[section]!;
    if (!state.visited) return const SizedBox.shrink();
    if (section == StreamDiscoverySection.search) {
      return buildSearchPage(tokens, horizontalPad);
    }
    return _buildStandardPage(section, state, tokens, horizontalPad);
  }

  Widget _buildStandardPage(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
    double horizontalPad,
  ) {
    final children = <Widget>[buildToolbar(section, state, tokens)];
    final hasPayload = state.items.isNotEmpty || state.calendarDays.isNotEmpty;
    if (state.stale || state.offline) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: buildStaleBanner(section, state, tokens),
        ),
      );
    }
    if (state.partial) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: buildInfoBanner(
            key: ValueKey<String>('stream-discovery-partial-${section.name}'),
            tokens: tokens,
            icon: Icons.incomplete_circle_outlined,
            color: const Color(0xFFFFCA58),
            text: '结果不完整，可重试或继续加载',
          ),
        ),
      );
    }
    if (state.notice != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: buildNoticeBanner(section, state, tokens),
        ),
      );
    }
    if (state.loading && !hasPayload) {
      children.add(buildLoadingBlock(section, tokens));
    } else if (!hasPayload && !state.busy && state.notice == null) {
      children.add(buildEmptyState(section, tokens));
    } else if (hasPayload) {
      if (state.busy) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: buildInlineLoading(),
          ),
        );
      }
      if (section == StreamDiscoverySection.calendar) {
        children.addAll(buildCalendarContent(section, state, tokens));
      } else {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: buildSubjectGrid(section, state.items, tokens),
          ),
        );
      }
      if (state.hasMore && !state.busy) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Center(
              child: OutlinedButton.icon(
                key: ValueKey<String>('stream-discovery-more-${section.name}'),
                style: compactButtonStyle(tokens),
                onPressed: () => loadMore(section),
                icon: const Icon(Icons.expand_more_rounded, size: 17),
                label: const Text('加载更多'),
              ),
            ),
          ),
        );
      } else if (!state.hasMore && !state.busy) {
        children.add(
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: Center(
              child: Text(
                '已加载全部',
                style: TextStyle(
                  color: Colors.white38,
                  fontSize: VelaTypographyTokens.label,
                ),
              ),
            ),
          ),
        );
      }
    }
    return SingleChildScrollView(
      key: ValueKey<String>('stream-discovery-scroll-${section.name}'),
      padding: EdgeInsets.fromLTRB(horizontalPad, 6, horizontalPad, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}
