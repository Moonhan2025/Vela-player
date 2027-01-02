// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart';

import '../../control_center/control_center_widgets.dart' show showControlCenterDialog;
import '../../control_center/network_settings_pane.dart';
import '../offline_metadata_notice.dart';
import '../stream_workspace/navigation.dart';
import '../search/workspace_search_page.dart';
import 'discovery_pill_bar.dart';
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
    this.onOpenIndex,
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
  final ValueChanged<WorkspaceSearchLocation>? onOpenIndex;

  @override
  State<StreamDiscoveryView> createState() => _StreamDiscoveryViewState();
}

class _StreamDiscoveryViewState extends DiscoveryResultsState {
  @override
  void selectSection(StreamDiscoverySection section) {
    final open = widget.onOpenIndex;
    if (section == StreamDiscoverySection.search && open != null) {
      final state = sections[section]!;
      open(discoveryIndexLocation(searchController.text, state.filters));
      return;
    }
    super.selectSection(section);
  }

  @override
  Widget build(BuildContext context) {
    final scope = OfflineMetadataScope.of(context);
    if (TickerMode.valuesOf(context).enabled) {
      final query = scope?.takeQuery?.call();
      if (query != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !TickerMode.valuesOf(context).enabled) return;
          searchController.text = query;
          if (widget.onOpenIndex case final open?) {
            open(discoveryIndexLocation(query, null, submitSources: true));
            return;
          }
          selectSection(StreamDiscoverySection.search);
          final workspace = context
              .findAncestorStateOfType<StreamNavigationState>();
          (widget.onFallbackSearch ?? workspace?.searchSources)?.call(query);
        });
      }
    }
    final tokens = VelaAppearanceScope.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 600;
    final horizontalPad = width >= 1600 ? 36.0 : (compact ? 16.0 : 28.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final inlineUtility = constraints.maxWidth >= 900;
        final activeState = sections[active]!;
        final showInlineUtility =
            inlineUtility && active != StreamDiscoverySection.search;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildHeader(tokens, compact: compact, horizontalPad: horizontalPad),
            if (activeState.localCaption case final caption?)
              Padding(
                padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 8),
                child: Text(caption, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: tokens.textSecondaryColor)),
              ),
            if (activeState.offline)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: horizontalPad),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        activeState.outage ?? '暂时无法连接 Bangumi，仍可搜索播放来源和本地番剧库',
                        style: TextStyle(color: tokens.textPrimaryColor),
                      ),
                    ),
                    TextButton(
                      onPressed: () => showControlCenterDialog<void>(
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
            if (active == StreamDiscoverySection.popular && !activeState.busy &&
                activeState.items.isEmpty && activeState.notice != null)
              TextButton(
                onPressed: () => selectSection(StreamDiscoverySection.search),
                child: const Text('榜单暂不可用，前往番剧索引'),
              ),
            if (!widget.hasConfiguredSources)
              _buildNoSourcesBanner(tokens, horizontalPad),
            Padding(
              padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 6),
              child: showInlineUtility
                  ? Row(
                      children: <Widget>[
                        Expanded(
                          child: DiscoveryPillBar(
                            active: active,
                            onSelected: selectSection,
                            onManageSources: widget.onManageSources,
                            showManageSources: widget.hasConfiguredSources,
                          ),
                        ),
                        const SizedBox(width: 12),
                        _buildUtilityStrip(
                          active,
                          activeState,
                          tokens,
                          inline: true,
                        ),
                      ],
                    )
                  : DiscoveryPillBar(
                      active: active,
                      onSelected: selectSection,
                      onManageSources: widget.onManageSources,
                      showManageSources: widget.hasConfiguredSources,
                    ),
            ),
            const SizedBox(height: 2),
            Expanded(
              child: IndexedStack(
                index: active.index,
                children: <Widget>[
                  for (final section in StreamDiscoverySection.values)
                    TickerMode(
                      enabled: section == active,
                      child: _buildSection(
                        section,
                        tokens,
                        horizontalPad,
                        inlineUtility: inlineUtility,
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      },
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
                    child: Icon(
                      Icons.arrow_back_rounded,
                      size: 19,
                      color: tokens.textSecondaryColor,
                    ),
                  ),
                ),
              ),
            ),
          );
    final titleBlock = Text(
      '发现',
      style: TextStyle(
        color: tokens.textPrimaryColor,
        fontSize: VelaTypographyTokens.display,
        fontWeight: FontWeight.w700,
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(
        horizontalPad,
        compact ? 10 : 14,
        horizontalPad,
        compact ? 6 : 8,
      ),
      child: Row(
        children: <Widget>[
          if (backButton != null) ...<Widget>[
            backButton,
            SizedBox(width: compact ? 10 : 12),
          ],
          Expanded(child: titleBlock),
        ],
      ),
    );
  }

  Widget _buildNoSourcesBanner(VelaVisualTokens tokens, double horizontalPad) {
    final status = tokens.statusColors(tokens.accentColor);
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 10),
      child: Container(
        key: const ValueKey<String>('stream-discovery-no-sources-banner'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: status.bg,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: status.border),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(Icons.info_outline_rounded, size: 16, color: status.fg),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '还没添加播放来源，可先浏览和追番。',
                style: TextStyle(
                  color: status.fg,
                  fontSize: VelaTypographyTokens.label,
                  height: 1.4,
                ),
              ),
            ),
            TextButton(onPressed: widget.onManageSources, child: const Text('导入来源')),
          ],
        ),
      ),
    );
  }

  Widget _buildSection(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
    double horizontalPad, {
    required bool inlineUtility,
  }) {
    final state = sections[section]!;
    if (!state.visited) return const SizedBox.shrink();
    if (section == StreamDiscoverySection.search) {
      return buildSearchPage(tokens, horizontalPad);
    }
    return _buildStandardPage(
      section,
      state,
      tokens,
      horizontalPad,
      inlineUtility: inlineUtility,
    );
  }

  Widget _buildUtilityStrip(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens, {
    bool inline = false,
  }) {
    final showCount =
        !inline &&
        section == StreamDiscoverySection.favorites &&
        state.items.isNotEmpty;
    final controls = buildDiscoveryActions(section, state);
    if (inline) return controls;
    if (!showCount) {
      return Align(
        alignment: AlignmentDirectional.centerEnd,
        child: controls,
      );
    }
    return Row(
      children: <Widget>[
        Text(
          '共 ${state.items.length} 部',
          style: TextStyle(
            color: tokens.textMutedColor,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: controls),
      ],
    );
  }

  Widget _buildStandardPage(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
    double horizontalPad, {
    required bool inlineUtility,
  }) {
    final children = <Widget>[
      if (!inlineUtility) _buildUtilityStrip(section, state, tokens),
    ];
    final hasPayload = state.items.isNotEmpty || state.calendarDays.isNotEmpty;
    children.addAll(buildMessages(section, state, tokens));
    if (state.loading && !hasPayload) {
      children.add(buildLoadingBlock(section, tokens));
    } else if (!hasPayload && !state.busy && state.notice == null) {
      children.add(buildEmptyState(section, tokens));
    } else if (hasPayload) {
      if (state.busy) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: buildInlineLoading(tokens),
          ),
        );
      }
      if (section == StreamDiscoverySection.calendar) {
        children.addAll(buildCalendarContent(section, state, tokens));
      } else {
        children.add(SizedBox(height: inlineUtility ? 6 : 8));
        children.add(buildSubjectGrid(section, state.items, tokens));
      }
      if (!state.busy &&
          (section != StreamDiscoverySection.calendar || state.hasMore)) {
        children.add(buildFooter(section, state, tokens));
      }
    }
    return buildScrollPage(section, horizontalPad, children);
  }
}
