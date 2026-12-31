// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart';
import '../../motion/vela_spring_motion.dart';
import '../../control_center/control_center_widgets.dart';

import 'models.dart';
import 'view.dart' show WorkDetailView;

typedef _PickerPolicy = ({bool canAdd, WorkSourceMode mode});

Future<SourcePickerResult?> showSourcePicker({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final tokens = VelaAppearanceScope.of(context);
  // The dialog route lives outside the detail subtree. Carry only its capabilities.
  final owner = context.widget;
  final policy = owner is WorkDetailView
      ? (canAdd: owner.onAddPlaySource != null, mode: owner.model.sourceMode)
      : null;
  return showDialog<SourcePickerResult>(
    context: context,
    routeSettings: RouteSettings(arguments: policy),
    barrierColor: tokens.scrimColor,
    animationStyle: AnimationStyle.noAnimation,
    builder: (context) => VelaAppearanceScope(
      tokens: tokens,
      child: tokens.workspaceActions(Builder(builder: builder)),
    ),
  );
}

class SourcePickerResult {
  const SourcePickerResult({
    this.sourceId,
    this.routeId,
    this.scope = WorkSourcePickScope.thisTime,
    this.addSource = false,
  });

  final String? sourceId;
  final String? routeId;
  final WorkSourcePickScope scope;
  final bool addSource;
}

class SourcePickerDialog extends StatefulWidget {
  const SourcePickerDialog({
    super.key,
    required this.chapter,
    required this.sources,
    this.anchor,
    this.loadRoads,
    this.initialSourceId,
    this.initialRouteId,
    this.initialScope = WorkSourcePickScope.thisTime,
  });

  final Future<List<WorkPlayRouteViewData>> Function(String, String)? loadRoads;
  final WorkChapterViewData chapter;
  final Offset? anchor;
  final List<WorkPlaySourceViewData> sources;
  final String? initialSourceId;
  final String? initialRouteId;
  final WorkSourcePickScope initialScope;

  @override
  State<SourcePickerDialog> createState() => _SourcePickerDialogState();
}

class _SourcePickerDialogState extends State<SourcePickerDialog> {
  String? _sourceId;
  String _routeId = '';
  WorkSourcePickScope _scope = WorkSourcePickScope.thisTime;

  bool _sourceUsable(WorkPlaySourceViewData source) =>
      source.isPlayable &&
      source.effectiveRoutes.any((route) => route.available);

  WorkPlaySourceViewData? get _selectedSource {
    for (final source in widget.sources) {
      if (source.sourceId == _sourceId) return source;
    }
    return null;
  }

  final _loaded = <String, List<WorkPlayRouteViewData>>{};
  final _pending = <String>{};
  List<WorkPlayRouteViewData> get _routes => [
    ...?_selectedSource?.effectiveRoutes,
    ...?_loaded[_sourceId],
  ];

  Future<void> _expand(String id) async {
    if (!_pending.add(id)) return;
    setState(() {});
    try {
      _loaded[id] = await widget.loadRoads!(id, widget.chapter.chapterKey);
    } catch (_) {
      _loaded[id] = [];
    } finally {
      if (mounted) setState(() => _pending.remove(id));
    }
  }

  bool get _canConfirm {
    final source = _selectedSource;
    if (source == null || !source.isPlayable) return false;
    final route = _routes
        .where((item) => item.routeId == _routeId && item.available)
        .firstOrNull;
    return route != null;
  }

  @override
  void initState() {
    super.initState();
    _scope = widget.initialScope;
    final usable = widget.sources.where(_sourceUsable).toList(growable: false);
    final initial =
        usable
            .where((source) => source.sourceId == widget.initialSourceId)
            .firstOrNull ??
        usable.firstOrNull;
    _sourceId = initial?.sourceId;
    if (!_canPrefer(initial)) _scope = WorkSourcePickScope.thisTime;
    if (initial != null) {
      final routes = initial.effectiveRoutes;
      final route =
          routes
              .where(
                (item) =>
                    item.routeId == widget.initialRouteId && item.available,
              )
              .firstOrNull ??
          routes.where((item) => item.available).firstOrNull;
      _routeId = route?.routeId ?? '';
    }
  }

  bool _canPrefer(WorkPlaySourceViewData? source) =>
      source != null && !source.isLocal && !source.sourceId.startsWith('ls:');

  void _chooseSource(WorkPlaySourceViewData source) {
    if (!_sourceUsable(source)) return;
    setState(() {
      _sourceId = source.sourceId;
      if (!_canPrefer(source)) _scope = WorkSourcePickScope.thisTime;
      final route = source.effectiveRoutes
          .where((item) => item.available)
          .firstOrNull;
      _routeId = route?.routeId ?? '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final args = ModalRoute.settingsOf(context)?.arguments;
    final policy = args is _PickerPolicy ? args : null;
    final noSource = !widget.sources.any(_sourceUsable);
    final size = MediaQuery.sizeOf(context);
    final displacement =
        (widget.anchor ?? size.bottomCenter(Offset.zero)) -
        size.center(Offset.zero);
    return Dialog(
      key: const ValueKey<String>('work-detail-source-dialog'),
      backgroundColor: tokens.canvasColor.withValues(alpha: 0),
      elevation: 0,
      child: VelaAnchoredSpringPopover(
        alignment: Alignment(
          (displacement.dx / 230).clamp(-1.0, 1.0),
          (displacement.dy / 280).clamp(-1.0, 1.0),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: SizedBox(
            width: 460,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '选择来源与线路',
                    style: TextStyle(
                      color: tokens.textPrimaryColor,
                      fontSize: VelaTypographyTokens.display,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Flexible(
                    child: SizedBox(
                      width: 420,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 460),
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                '章节：${widget.chapter.displayTitle}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: tokens.textSecondaryColor,
                                  fontSize: VelaTypographyTokens.label,
                                ),
                              ),
                              const SizedBox(height: 10),
                              if (noSource)
                                Text(
                                  '当前没有符合来源策略的可用来源',
                                  style: controlCenterSecondaryText.copyWith(
                                    color: tokens.textSecondaryColor,
                                  ),
                                ),
                              if (noSource && policy?.mode == WorkSourceMode.localOnly)
                                Text(
                                  '仅本地模式下不会使用在线来源',
                                  style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
                                ),
                              if (widget.sources.isNotEmpty) ...<Widget>[
                                Text(
                                  policy == null ? '来源' : '来源 · ${policy.mode.label}',
                                  style: TextStyle(
                                    color: tokens.textSecondaryColor,
                                    fontSize: VelaTypographyTokens.label,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                for (final source
                                    in widget.sources) ...<Widget>[
                                  _buildSourceTile(tokens, source),
                                  const SizedBox(height: 6),
                                ],
                              ],
                              if (!noSource) ...<Widget>[
                                const SizedBox(height: 6),
                                Text(
                                  '线路',
                                  style: TextStyle(
                                    color: tokens.textSecondaryColor,
                                    fontSize: VelaTypographyTokens.label,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                if (_selectedSource?.isLocal == false &&
                                    widget.loadRoads != null &&
                                    (_loaded[_sourceId]?.isEmpty ?? true))
                                  TextButton(
                                    onPressed: _pending.contains(_sourceId)
                                        ? null
                                        : () => _expand(_sourceId!),
                                    child: Text(
                                      _pending.contains(_sourceId)
                                          ? '正在查找线路…'
                                          : _loaded.containsKey(_sourceId)
                                          ? '暂无线路，重试'
                                          : '展开线路',
                                    ),
                                  ),
                                if (_selectedSource == null)
                                  Text(
                                    '请选择可用来源',
                                    style: controlCenterSecondaryText.copyWith(
                                      color: tokens.textSecondaryColor,
                                    ),
                                  )
                                else
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: <Widget>[
                                      for (final route in _routes)
                                        tokens.choiceChip(
                                          key: ValueKey<String>(
                                            'work-detail-route-option-${route.routeId}',
                                          ),
                                          label: route.displayLabel,
                                          selected: _routeId == route.routeId,
                                          showCheckmark: false,
                                          animationStyle:
                                              controlCenterChipAnimation(
                                                tokens,
                                              ),
                                          onSelected: route.available
                                              ? (_) => setState(
                                                  () =>
                                                      _routeId = route.routeId,
                                                )
                                              : null,
                                        ),
                                    ],
                                  ),
                                const SizedBox(height: 12),
                                Text(
                                  '应用范围',
                                  style: TextStyle(
                                    color: tokens.textSecondaryColor,
                                    fontSize: VelaTypographyTokens.label,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: <Widget>[
                                    tokens.choiceChip(
                                      key: const ValueKey<String>(
                                        'work-detail-scope-thisTime',
                                      ),
                                      label: WorkSourcePickScope.thisTime.label,
                                      selected:
                                          _scope ==
                                          WorkSourcePickScope.thisTime,
                                      showCheckmark: false,
                                      animationStyle:
                                          controlCenterChipAnimation(tokens),
                                      onSelected: (_) => setState(
                                        () => _scope =
                                            WorkSourcePickScope.thisTime,
                                      ),
                                    ),
                                    if (_canPrefer(_selectedSource)) tokens.choiceChip(
                                      key: const ValueKey<String>(
                                        'work-detail-scope-workPreference',
                                      ),
                                      label: WorkSourcePickScope
                                          .workPreference
                                          .label,
                                      selected:
                                          _scope ==
                                          WorkSourcePickScope.workPreference,
                                      showCheckmark: false,
                                      animationStyle:
                                          controlCenterChipAnimation(tokens),
                                      onSelected: (_) => setState(
                                        () => _scope =
                                            WorkSourcePickScope.workPreference,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  OverflowBar(
                    alignment: MainAxisAlignment.end,
                    spacing: 8,
                    children: <Widget>[
                      if (noSource && policy?.canAdd == true)
                        TextButton(
                          key: const ValueKey<String>(
                            'work-detail-dialog-add-source',
                          ),
                          onPressed: () => Navigator.of(context)
                              .pop(const SourcePickerResult(addSource: true)),
                          child: const Text('添加播放来源'),
                        ),
                      TextButton(
                        key: const ValueKey<String>(
                          'work-detail-source-cancel',
                        ),
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        key: const ValueKey<String>(
                          'work-detail-source-confirm',
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: tokens.actionAccentColor,
                          foregroundColor: tokens.onActionAccentColor,
                          shape: const RoundedRectangleBorder(
                            borderRadius:
                                VelaVisualTokensFlutterX.controlRadius,
                          ),
                        ),
                        onPressed: _canConfirm
                            ? () => Navigator.of(context).pop(
                                SourcePickerResult(
                                  sourceId: _sourceId,
                                  routeId: _routeId,
                                  scope: _scope,
                                ),
                              )
                            : null,
                        child: const Text('应用来源'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSourceTile(
    VelaVisualTokens tokens,
    WorkPlaySourceViewData source,
  ) {
    final usable = _sourceUsable(source);
    final selected = _sourceId == source.sourceId;
    final details = <String>[
      source.isLocal ? '本地' : '在线',
      if (source.detailLabel != null && source.detailLabel!.trim().isNotEmpty)
        source.detailLabel!.trim(),
      source.availabilityLabel,
    ];
    final VoidCallback? choose = usable ? () => _chooseSource(source) : null;
    final tile = InkWell(
      key: ValueKey<String>('work-detail-source-option-${source.sourceId}'),
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      canRequestFocus: false,
      excludeFromSemantics: true,
      onTap: choose,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? (tokens.isLight
                    ? tokens.accentSelectedBgColor
                    : tokens.accentColor.withValues(alpha: 0.14))
              : tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(
            color: selected
                ? (tokens.isLight
                      ? tokens.accentSubtleBorderColor
                      : tokens.accentColor)
                : tokens.hairlineBorderColor,
          ),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 16,
              color: selected ? tokens.accentTextColor : tokens.textMutedColor,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    source.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: usable
                          ? tokens.textPrimaryColor
                          : tokens.textDisabledColor,
                      fontSize: VelaTypographyTokens.body,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    details.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: usable
                          ? tokens.textSecondaryColor
                          : tokens.textDisabledColor,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return VelaFocusableButton(onActivate: choose, selected: selected, child: tile);
  }
}
