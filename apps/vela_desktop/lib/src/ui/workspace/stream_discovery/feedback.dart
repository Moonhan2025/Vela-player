// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../vela_loading_indicator.dart';

import 'cards.dart';
import 'models.dart';
import 'requests.dart';

abstract class DiscoveryFeedbackState extends DiscoveryRequestState {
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
          style: const TextStyle(
            color: Colors.white,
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
        foregroundColor: Colors.white,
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
      color: const Color(0xFFFFCA58),
      text: text,
    );
  }

  Widget buildInfoBanner({
    required Key key,
    required VelaVisualTokens tokens,
    required IconData icon,
    required Color color,
    required String text,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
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
    final color = cancelled ? const Color(0xFFFFCA58) : const Color(0xFFFF6B6B);
    return Container(
      key: ValueKey<String>('stream-discovery-error-${section.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            cancelled
                ? Icons.info_outline_rounded
                : Icons.error_outline_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              state.notice ?? '',
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            key: ValueKey<String>('stream-discovery-retry-${section.name}'),
            style: compactButtonStyle(tokens),
            onPressed: state.busy ? null : () => retry(section),
            child: const Text('重试'),
          ),
        ],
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
        children: const <Widget>[
          VelaLoadingIndicator(size: 28),
          SizedBox(height: 12),
          Text(
            '加载中…',
            style: TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ],
      ),
    );
  }

  Widget buildInlineLoading() => Row(
    children: const <Widget>[
      SizedBox(width: 16, height: 16, child: VelaLoadingIndicator(size: 16)),
      SizedBox(width: 8),
      Text(
        '正在更新…',
        style: TextStyle(
          color: Colors.white54,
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
          Icon(emptyIcon(section), size: 34, color: Colors.white24),
          const SizedBox(height: 10),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.body,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget buildSearchPrompt() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 12),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: const <Widget>[
        Icon(Icons.travel_explore_rounded, size: 34, color: Colors.white24),
        SizedBox(height: 10),
        Text(
          '输入关键词开始在线搜索',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.white54,
            fontSize: VelaTypographyTokens.body,
          ),
        ),
      ],
    ),
  );
}
