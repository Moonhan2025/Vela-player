// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';
import '../../motion/vela_spring_motion.dart';
import '../../vela_loading_indicator.dart';
import '../../vela_micro_widgets.dart';

import 'cards.dart';
import 'discovery_controls.dart';
import 'models.dart';
import 'requests.dart';

abstract class DiscoveryFeedbackState extends DiscoveryRequestState {
  final _controllers = <StreamDiscoverySection, ScrollController>{};

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Widget buildScrollPage(
    StreamDiscoverySection section,
    double horizontalPad,
    List<Widget> children,
  ) {
    final controller = _controllers.putIfAbsent(section, () {
      final scroll = ScrollController();
      if (section == StreamDiscoverySection.popular) {
        scroll.addListener(() {
          if (active == section) RawTooltip.dismissAllToolTips();
        });
      }
      return scroll;
    });
    return VelaSmoothWheelScroll(
      controller: controller,
      child: CustomScrollView(
        controller: controller,
        key: ValueKey('stream-discovery-scroll-${section.name}'),
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(horizontalPad, 6, horizontalPad, 32),
            sliver: SliverMainAxisGroup(
              slivers: [
                for (final child in children)
                  if (child is SliverGrid || child is SliverList)
                    child
                  else
                    SliverToBoxAdapter(child: child),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget buildFooter(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
  ) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: Center(
      child: state.hasMore
          ? VelaTactilePress(
              enableHoverLift: false,
              pressedScale: .98,
              child: OutlinedButton.icon(
                key: ValueKey('stream-discovery-more-${section.name}'),
                style: _moreButtonStyle(tokens),
                onPressed: () => loadMore(section),
                icon: const Icon(Icons.expand_more_rounded, size: 18),
                label: const Text('加载更多'),
              ),
            )
          : Text(
              '已加载全部',
              style: TextStyle(
                color: tokens.textMutedColor,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
    ),
  );

  ButtonStyle _moreButtonStyle(VelaVisualTokens tokens) => OutlinedButton.styleFrom(
    minimumSize: const Size(120, 40),
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    visualDensity: VisualDensity.standard,
    foregroundColor: tokens.textPrimaryColor,
    overlayColor: Colors.transparent,
    shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
    textStyle: const TextStyle(
      fontSize: VelaTypographyTokens.body,
      height: 1.35,
      fontWeight: FontWeight.w600,
    ),
  ).copyWith(
    backgroundColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.pressed)) return tokens.controlActiveFillColor;
      if (states.contains(WidgetState.hovered)) return tokens.controlHoverFillColor;
      return tokens.controlFillColor;
    }),
    side: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.focused)
        ? BorderSide(color: tokens.focusRingColor, width: 2)
        : BorderSide(color: tokens.hairlineBorderColor)),
  );

  Widget buildToolbar(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens, {
    String? title,
  }) {
    return Row(
      children: [
        Expanded(
          child: Text(
            title ?? sectionTitle(section),
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        buildDiscoveryActions(section, state),
      ],
    );
  }

  Widget buildDiscoveryActions(
    StreamDiscoverySection section,
    SectionState state,
  ) {
    return Wrap(
      spacing: 8, runSpacing: 6, alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (state.busy)
          DiscoveryAction(
            key: ValueKey('stream-discovery-cancel-${section.name}'),
            icon: Icons.stop_circle_outlined, label: '取消',
            onPressed: () => cancel(section),
          ),
        DiscoveryAction(
          key: ValueKey('stream-discovery-refresh-${section.name}'),
          icon: Icons.refresh_rounded, label: '刷新',
          onPressed: () => refresh(section),
        ),
      ],
    );
  }

  Widget periodStyle(VelaVisualTokens tokens, Widget controls) {
    final status = tokens.statusColors(tokens.accentColor);
    return DefaultTextStyle.merge(
      style: TextStyle(
        color: tokens.textPrimaryColor,
        fontSize: VelaTypographyTokens.body,
        fontWeight: FontWeight.w600,
      ),
      child: TextButtonTheme(
        data: TextButtonThemeData(
          style: tokens.workspaceActionStyle.copyWith(
            textStyle: const WidgetStatePropertyAll(
              TextStyle(fontSize: VelaTypographyTokens.label, fontWeight: FontWeight.w600),
            ),
            backgroundColor: WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.disabled)
                    ? tokens.insetSurfaceColor
                    : tokens.controlFillColor),
            foregroundColor: WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.disabled) ? tokens.textDisabledColor : status.fg),
            side: _controlEdge(tokens),
          ),
        ),
        child: controls,
      ),
    );
  }

  WidgetStateBorderSide _controlEdge(VelaVisualTokens tokens) =>
      WidgetStateBorderSide.resolveWith((states) =>
          states.contains(WidgetState.focused)
              ? BorderSide(color: tokens.focusRingColor, width: 2)
              : BorderSide.none);

  Widget rankingStyle(VelaVisualTokens tokens, Widget controls) {
    return Row(
      children: [
        Flexible(child: controls),
        const SizedBox(width: 6),
        VelaTooltip(
          message: '热度沿用来源顺序，排名和评分只在每页内排序。角标显示来源提供的排名。',
          child: Builder(builder: (context) {
            void showHelp() {
              context.findAncestorStateOfType<RawTooltipState>()?.ensureTooltipVisible();
            }
            return VelaFocusableButton(
              label: '排序说明',
              onActivate: showHelp,
              onFocusChange: (focused) {
                if (!focused) RawTooltip.dismissAllToolTips();
              },
              child: InkWell(
                onTap: showHelp,
                canRequestFocus: false,
                excludeFromSemantics: true,
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                child: SizedBox.square(
                  dimension: 34,
                  child: Icon(Icons.info_outline_rounded, size: 16, color: tokens.iconMutedColor),
                ),
              ),
            );
          }),
        ),
      ],
    );
  }

  Widget themedRankedCard(
    StreamDiscoverySection section,
    BangumiSubjectCandidate item,
    VelaVisualTokens tokens,
    Widget card,
  ) {
    final ranked = rankedCard(section, item, card);
    if (identical(ranked, card)) return card;
    final status = tokens.statusColors(tokens.accentColor);
    return LayoutBuilder(
      builder: (context, constraints) {
        final theme = Theme.of(context);
        final style = theme.textTheme.bodyMedium!.copyWith(
          color: status.fg,
          fontSize: VelaTypographyTokens.caption,
          fontWeight: FontWeight.w700,
          letterSpacing: 0,
          height: 1.2,
        );
        // A09 owns the single, unbounded badge. Reserve its left inset and
        // padding, a gap, and the full right-hand favorite target.
        final room = constraints.maxWidth - (6 + 8 + 6 + 30 + 8);
        final width = TextPainter.computeWidth(
          text: TextSpan(text: '#${item.rank}', style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        );
        final ink = width > room && room > 0
            ? style.copyWith(fontSize: VelaTypographyTokens.caption * room / width)
            : style;
        return Theme(
          data: theme.copyWith(
            canvasColor: status.bg,
            textTheme: theme.textTheme.copyWith(bodyMedium: ink),
          ),
          child: ranked,
        );
      },
    );
  }

  Iterable<Widget> buildMessages(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
  ) {
    return <Widget>[
      if (state.stale || state.offline)
        buildStaleBanner(section, state, tokens),
      if (state.partial)
        buildInfoBanner(
          key: ValueKey('stream-discovery-partial-${section.name}'),
          tokens: tokens,
          icon: Icons.incomplete_circle_outlined,
          text: '结果不完整，可重试或继续加载',
        ),
      if (state.notice != null) buildNoticeBanner(section, state, tokens),
    ].map(
      (child) => Padding(padding: const EdgeInsets.only(top: 10), child: child),
    );
  }

  Widget buildStaleBanner(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
  ) {
    final String text;
    if (state.offline && state.outage?.startsWith('Bangumi') == true) {
      text = state.stale ? '正在显示缓存内容' : '可继续搜索播放来源和本地番剧库';
    } else if (state.offline && state.stale) {
      text = '离线中 · 显示已过期的缓存内容';
    } else if (state.offline) {
      text = '离线中 · 显示缓存内容';
    } else {
      text = '缓存已过期 · 仍可查看，可点击刷新';
    }
    return buildInfoBanner(
      key: ValueKey<String>('stream-discovery-stale-${section.name}'),
      tokens: tokens,
      icon: state.offline
          ? Icons.wifi_off_rounded
          : Icons.history_toggle_off_rounded,
      text: text,
    );
  }

  Widget buildInfoBanner({
    required Key key,
    required VelaVisualTokens tokens,
    required IconData icon,
    required String text,
    Widget? action,
    bool error = false,
  }) {
    final status = tokens.statusColors(
      error
          ? tokens.dangerColor
          : Color(VelaAccentPalette.amberGold.primaryArgb),
    );
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: status.bg,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: status.border),
      ),
      child: Row(
        crossAxisAlignment: action == null
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: <Widget>[
          Icon(icon, size: 16, color: status.fg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: status.fg,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
          if (action != null) ...[const SizedBox(width: 8), action],
        ],
      ),
    );
  }

  Widget buildNoticeBanner(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
  ) {
    final cancelled = state.errorIsCancelled;
    return buildInfoBanner(
      key: ValueKey('stream-discovery-error-${section.name}'),
      tokens: tokens,
      icon: cancelled
          ? Icons.info_outline_rounded
          : Icons.error_outline_rounded,
      error: !cancelled,
      text: state.notice ?? '',
      action: DiscoveryAction(
        key: ValueKey('stream-discovery-retry-${section.name}'),
        onPressed: state.busy ? null : () => retry(section),
        icon: Icons.replay_rounded, label: '重试',
      ),
    );
  }

  Widget buildLoadingBlock(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
  ) {
    return Padding(
      key: ValueKey<String>('stream-discovery-loading-${section.name}'),
      padding: const EdgeInsets.symmetric(vertical: 44),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const SizedBox(
            width: 96,
            height: 8,
            child: VelaSkeletonShimmer(active: true, mediaVisible: false),
          ),
          const SizedBox(height: 12),
          Text(
            '加载中…',
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ],
      ),
    );
  }

  Widget buildInlineLoading(VelaVisualTokens tokens) => Row(
    children: <Widget>[
      const SizedBox(
        width: 16,
        height: 16,
        child: VelaLoadingIndicator(size: 16),
      ),
      const SizedBox(width: 8),
      Text(
        '正在更新…',
        style: TextStyle(
          color: tokens.textSecondaryColor,
          fontSize: VelaTypographyTokens.label,
        ),
      ),
    ],
  );

  Widget buildEmptyState(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
  ) {
    final message = switch (section) {
      StreamDiscoverySection.currentSeason =>
        sections[section]!.anchor != null ? '该季暂无已公布的新番' : '本季暂无内容',
      StreamDiscoverySection.calendar => '日历暂无内容',
      StreamDiscoverySection.popular => '暂无热门内容',
      StreamDiscoverySection.favorites => '还没有追番或收藏',
      StreamDiscoverySection.search => '没有找到相关作品，试试中文、日文或别名',
    };
    return Padding(
      key: ValueKey<String>('stream-discovery-empty-${section.name}'),
      padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(emptyIcon(section), size: 34, color: tokens.iconMutedColor),
          const SizedBox(height: 10),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.body,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget buildSearchPrompt(VelaVisualTokens tokens) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 12),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(
          Icons.travel_explore_rounded,
          size: 34,
          color: tokens.iconMutedColor,
        ),
        const SizedBox(height: 10),
        Text(
          '输入关键词开始在线搜索',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.body,
          ),
        ),
      ],
    ),
  );
}
