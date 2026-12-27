// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';
import '../../motion/vela_spring_motion.dart';
import '../../vela_loading_indicator.dart';

import 'cards.dart';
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
    final controller = _controllers.putIfAbsent(section, ScrollController.new);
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
          ? OutlinedButton.icon(
              key: ValueKey('stream-discovery-more-${section.name}'),
              style: compactButtonStyle(tokens),
              onPressed: () => loadMore(section),
              icon: const Icon(Icons.expand_more_rounded, size: 17),
              label: const Text('加载更多'),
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

  Widget buildToolbar(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens, {
    String? title,
  }) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Text(
          title ?? sectionTitle(section),
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (state.busy)
          OutlinedButton.icon(
            key: ValueKey<String>('stream-discovery-cancel-${section.name}'),
            style: compactButtonStyle(tokens),
            onPressed: () => cancel(section),
            icon: const Icon(Icons.stop_circle_outlined, size: 15),
            label: const Text('取消'),
          ),
        OutlinedButton.icon(
          key: ValueKey<String>('stream-discovery-refresh-${section.name}'),
          style: compactButtonStyle(tokens),
          onPressed: () => refresh(section),
          icon: const Icon(Icons.refresh_rounded, size: 15),
          label: const Text('刷新'),
        ),
      ],
    );
  }

  ButtonStyle compactButtonStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: tokens.textPrimaryColor,
        side: BorderSide(color: tokens.hairlineBorderColor),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      );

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
      action: OutlinedButton(
        key: ValueKey('stream-discovery-retry-${section.name}'),
        style: compactButtonStyle(tokens),
        onPressed: state.busy ? null : () => retry(section),
        child: const Text('重试'),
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
      StreamDiscoverySection.currentSeason => '本季暂无内容',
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
