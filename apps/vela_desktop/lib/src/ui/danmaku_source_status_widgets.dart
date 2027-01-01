import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';
import 'control_center/control_center_widgets.dart';

String danmakuSourceHealthStateLabel(
  DanmakuSourceHealthState state, {
  int hitCount = 0,
}) => switch (state) {
  DanmakuSourceHealthState.unqueried => '未查询',
  DanmakuSourceHealthState.querying => '查询中',
  DanmakuSourceHealthState.hit => hitCount > 0 ? '命中 $hitCount' : '命中',
  DanmakuSourceHealthState.notFound => '未找到',
  DanmakuSourceHealthState.timeout => '超时',
  DanmakuSourceHealthState.cooldown => '冷却',
  DanmakuSourceHealthState.disabled => '关闭',
  DanmakuSourceHealthState.unavailable => '状态不可用',
};

String danmakuSourceHealthLabel(DanmakuSourceStatusSnapshot snapshot) {
  // Endpoint successes include empty replies and retries with alternate titles.
  if (_isEndpoint(snapshot) && snapshot.state == DanmakuSourceHealthState.hit) {
    return '已响应';
  }
  return danmakuSourceHealthStateLabel(snapshot.state, hitCount: snapshot.hitCount);
}

Color danmakuSourceHealthColor(
  BuildContext context,
  DanmakuSourceHealthState state,
) {
  final tokens = VelaAppearanceScope.of(context);
  final accent = tokens.accentColor;
  return switch (state) {
    DanmakuSourceHealthState.hit => accent,
    DanmakuSourceHealthState.timeout ||
    DanmakuSourceHealthState.cooldown => kControlCenterWarning,
    DanmakuSourceHealthState.unavailable => kControlCenterDanger,
    DanmakuSourceHealthState.disabled => tokens.textMutedColor,
    DanmakuSourceHealthState.notFound ||
    DanmakuSourceHealthState.querying ||
    DanmakuSourceHealthState.unqueried => tokens.textSecondaryColor,
  };
}

/// Derives unqueried/disabled status entries from currently loaded sources.
List<DanmakuSourceStatusSnapshot> danmakuStatusSnapshotsFromSources(
  List<DanmakuSourceInfo> sources,
) {
  final now = DateTime.now();
  return <DanmakuSourceStatusSnapshot>[
    for (final source in sources)
      DanmakuSourceStatusSnapshot(
        sourceKey: source.sourceId,
        displayName: source.label.trim().isEmpty
            ? source.sourceId
            : source.label.trim(),
        enabled: source.enabled,
        state: !source.enabled
            ? DanmakuSourceHealthState.disabled
            : source.commentCount > 0
            ? DanmakuSourceHealthState.hit
            : DanmakuSourceHealthState.unqueried,
        hitCount: source.commentCount,
        updatedAt: now,
      ),
  ];
}

/// Compact state badge for one danmaku source.
class DanmakuSourceStatusBadge extends StatelessWidget {
  const DanmakuSourceStatusBadge({super.key, required this.snapshot});

  final DanmakuSourceStatusSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final badge = VelaAppearanceScope.of(context).statusColors(
      danmakuSourceHealthColor(context, snapshot.state),
    );
    final label = danmakuSourceHealthLabel(snapshot);
    return Container(
      key: key ?? ValueKey<String>('danmaku-source-badge-${snapshot.sourceKey}'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: badge.bg,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: badge.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: badge.fg, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              color: badge.fg,
              fontSize: VelaTypographyTokens.caption,
              fontWeight: FontWeight.w600,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

bool _isEndpoint(DanmakuSourceStatusSnapshot row) =>
    !row.providerManaged && row.sourceKey.startsWith('endpoint:');

/// Recent service statistics and already loaded comments have different scopes.
class DanmakuSourceStatusBadgeStrip extends StatelessWidget {
  const DanmakuSourceStatusBadgeStrip({
    super.key,
    required this.snapshots,
    this.emptyText,
  });

  final List<DanmakuSourceStatusSnapshot> snapshots;
  final String? emptyText;

  @override
  Widget build(BuildContext context) {
    if (snapshots.isEmpty) {
      final empty = emptyText;
      if (empty == null) return const SizedBox.shrink();
      return Text(empty, style: controlCenterTextTheme(context).bodySmall);
    }
    final managed = snapshots.any((row) => row.providerManaged);
    final endpointOnly = snapshots.every(_isEndpoint);
    final caption = managed ? '近期来源状态' : endpointOnly ? '仅显示服务状态' : '已加载的弹幕';
    final style = controlCenterTextTheme(context).bodySmall;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 58),
      child: SingleChildScrollView(
        primary: false,
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 6,
          children: [
            Text(caption, style: style),
            for (final (index, row) in snapshots.indexed)
              if (!managed || !_isEndpoint(row))
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 116),
                      child: Text(
                        _isEndpoint(row) ? '服务 ${index + 1}' : row.displayName,
                        style: style,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 4),
                    DanmakuSourceStatusBadge(snapshot: row),
                  ],
                ),
          ],
        ),
      ),
    );
  }
}

/// UI-level result of a dual-layer danmaku source breaker reset.
class DanmakuSourceResetOutcome {
  const DanmakuSourceResetOutcome({
    this.clientReset = true,
    this.serverReset = false,
    this.externalUntouched = false,
    this.statuses = const <DanmakuSourceStatusSnapshot>[],
    this.message,
  });

  final bool clientReset;
  final bool serverReset;
  final bool externalUntouched;
  final List<DanmakuSourceStatusSnapshot> statuses;
  final String? message;

  String get summaryText {
    final custom = message?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    if (externalUntouched) {
      return '外置弹幕服务的服务端状态不可控，已仅重置本机记录';
    }
    if (serverReset) return '已重置本机与弹幕服务端的来源状态';
    if (clientReset) return '已重置本机来源状态';
    return '暂时无法重置来源状态';
  }
}

/// Source status list with single-source switches, offline-cache retention
/// notice and the dual-layer breaker reset action.
class DanmakuSourceStatusPanel extends StatefulWidget {
  const DanmakuSourceStatusPanel({
    super.key,
    required this.snapshots,
    this.onSourceEnabledChanged,
    this.onResetBreakers,
    this.externalServiceInUse = false,
  });

  final List<DanmakuSourceStatusSnapshot> snapshots;
  final Future<void> Function(String sourceKey, bool enabled)?
  onSourceEnabledChanged;
  final Future<DanmakuSourceResetOutcome> Function()? onResetBreakers;
  final bool externalServiceInUse;

  @override
  State<DanmakuSourceStatusPanel> createState() =>
      _DanmakuSourceStatusPanelState();
}

class _DanmakuSourceStatusPanelState extends State<DanmakuSourceStatusPanel> {
  bool _resetting = false;
  DanmakuSourceResetOutcome? _outcome;

  Future<void> _reset() async {
    final reset = widget.onResetBreakers;
    if (_resetting || reset == null) return;
    setState(() {
      _resetting = true;
      _outcome = null;
    });
    try {
      final outcome = await reset();
      if (mounted) setState(() => _outcome = outcome);
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[
      for (final snapshot in widget.snapshots)
        _DanmakuSourceRow(
          snapshot: snapshot,
          onChanged: widget.onSourceEnabledChanged == null
              ? null
              : (enabled) => unawaited(
                  widget.onSourceEnabledChanged!(snapshot.sourceKey, enabled),
                ),
        ),
      if (widget.snapshots.isNotEmpty && widget.snapshots.every(_isEndpoint))
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Text(
            '当前仅显示服务状态，暂时无法查看各来源的查询情况。',
            style: controlCenterTextTheme(context).bodySmall,
          ),
        ),
      if (widget.snapshots.isEmpty)
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Text('尚未查询来源状态', style: controlCenterTextTheme(context).bodySmall),
        ),
      Padding(
        padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Text(
          '关闭来源只会停止后续查询，已缓存的离线弹幕仍会保留。',
          key: ValueKey<String>('danmaku-source-offline-cache-note'),
          style: controlCenterTextTheme(context).bodySmall,
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            ControlCenterActionButton(
              buttonKey: const ValueKey<String>(
                'danmaku-source-reset-breakers',
              ),
              variant: ControlCenterActionVariant.secondary,
              icon: Icons.restart_alt_rounded,
              label: _resetting ? '正在重置…' : '重置来源状态',
              onPressed: _resetting || widget.onResetBreakers == null
                  ? null
                  : () => unawaited(_reset()),
            ),
            const SizedBox(height: 6),
            Text(
              widget.externalServiceInUse
                  ? '当前使用外置弹幕服务：服务端状态不可控，重置只清理本机记录。'
                  : '重置会清理本机与内置弹幕服务的冷却状态；若使用外置弹幕服务，服务端状态不可控，本机仅清理本地记录。',
              key: const ValueKey<String>('danmaku-source-external-note'),
              style: controlCenterTextTheme(context).bodySmall,
            ),
            if (_outcome != null) ...<Widget>[
              const SizedBox(height: 6),
              Semantics(
                liveRegion: true,
                child: Text(
                  _outcome!.summaryText,
                  key: const ValueKey<String>('danmaku-source-reset-result'),
                  style: controlCenterTextTheme(context).bodySmall!.copyWith(
                    color: _outcome!.externalUntouched || !_outcome!.clientReset
                        ? VelaAppearanceScope.of(context).statusFg(kControlCenterWarning)
                        : VelaAppearanceScope.of(context).focusRingColor,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ];
    return ControlCenterGroupedCard(children: rows);
  }
}

class _DanmakuSourceRow extends StatelessWidget {
  const _DanmakuSourceRow({required this.snapshot, this.onChanged});

  final DanmakuSourceStatusSnapshot snapshot;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final badge = DanmakuSourceStatusBadge(snapshot: snapshot);
    final name = Text(
      snapshot.displayName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: controlCenterTextTheme(context).titleSmall,
    );
    // Endpoint breaker snapshots report connectivity, not a source preference.
    final endpoint = _isEndpoint(snapshot);
    final toggle = ControlCenterToggle(
      switchKey: ValueKey<String>('danmaku-source-toggle-${snapshot.sourceKey}'),
      value: snapshot.enabled,
      onChanged: onChanged,
    );
    return Padding(
      key: ValueKey<String>('danmaku-source-row-${snapshot.sourceKey}'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 300) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(child: name),
                    if (!endpoint) ...[const SizedBox(width: 8), toggle],
                  ],
                ),
                const SizedBox(height: 4),
                Align(alignment: Alignment.centerLeft, child: badge),
              ],
            );
          }
          return Row(
            children: <Widget>[
              Expanded(child: name),
              const SizedBox(width: 8),
              badge,
              if (!endpoint) ...[const SizedBox(width: 8), toggle],
            ],
          );
        },
      ),
    );
  }
}
