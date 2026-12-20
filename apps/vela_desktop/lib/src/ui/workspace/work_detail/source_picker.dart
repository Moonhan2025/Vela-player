// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';

import 'models.dart';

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
    this.loadRoads,
    this.initialSourceId,
    this.initialRouteId,
    this.initialScope = WorkSourcePickScope.thisTime,
  });

  final Future<List<WorkPlayRouteViewData>> Function(String, String)? loadRoads;
  final WorkChapterViewData chapter;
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

  void _chooseSource(WorkPlaySourceViewData source) {
    if (!_sourceUsable(source)) return;
    setState(() {
      _sourceId = source.sourceId;
      final route = source.effectiveRoutes
          .where((item) => item.available)
          .firstOrNull;
      _routeId = route?.routeId ?? '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return AlertDialog(
      key: const ValueKey<String>('work-detail-source-dialog'),
      backgroundColor: tokens.surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      title: const Text(
        '选择来源与线路',
        style: TextStyle(
          color: Colors.white,
          fontSize: VelaTypographyTokens.display,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: SizedBox(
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
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: VelaTypographyTokens.label,
                  ),
                ),
                const SizedBox(height: 10),
                if (widget.sources.isEmpty)
                  const Text(
                    '当前没有符合来源策略的可用来源',
                    style: controlCenterSecondaryText,
                  )
                else ...<Widget>[
                  const Text(
                    '来源',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final source in widget.sources) ...<Widget>[
                    _buildSourceTile(tokens, source),
                    const SizedBox(height: 6),
                  ],
                  const SizedBox(height: 6),
                  const Text(
                    '线路',
                    style: TextStyle(
                      color: Colors.white70,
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
                    const Text('请选择可用来源', style: controlCenterSecondaryText)
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final route in _routes)
                          ChoiceChip(
                            key: ValueKey<String>(
                              'work-detail-route-option-${route.routeId}',
                            ),
                            label: Text(route.displayLabel),
                            selected: _routeId == route.routeId,
                            chipAnimationStyle: controlCenterChipAnimation(
                              tokens,
                            ),
                            selectedColor: tokens.accentColor.withValues(
                              alpha: 0.24,
                            ),
                            checkmarkColor: tokens.accentColor,
                            onSelected: route.available
                                ? (_) =>
                                      setState(() => _routeId = route.routeId)
                                : null,
                          ),
                      ],
                    ),
                  const SizedBox(height: 12),
                  const Text(
                    '应用范围',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      ChoiceChip(
                        key: const ValueKey<String>(
                          'work-detail-scope-thisTime',
                        ),
                        label: Text(WorkSourcePickScope.thisTime.label),
                        selected: _scope == WorkSourcePickScope.thisTime,
                        chipAnimationStyle: controlCenterChipAnimation(tokens),
                        selectedColor: tokens.accentColor.withValues(
                          alpha: 0.24,
                        ),
                        checkmarkColor: tokens.accentColor,
                        onSelected: (_) => setState(
                          () => _scope = WorkSourcePickScope.thisTime,
                        ),
                      ),
                      ChoiceChip(
                        key: const ValueKey<String>(
                          'work-detail-scope-workPreference',
                        ),
                        label: Text(WorkSourcePickScope.workPreference.label),
                        selected: _scope == WorkSourcePickScope.workPreference,
                        chipAnimationStyle: controlCenterChipAnimation(tokens),
                        selectedColor: tokens.accentColor.withValues(
                          alpha: 0.24,
                        ),
                        checkmarkColor: tokens.accentColor,
                        onSelected: (_) => setState(
                          () => _scope = WorkSourcePickScope.workPreference,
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
      actions: <Widget>[
        if (widget.sources.isEmpty)
          TextButton(
            key: const ValueKey<String>('work-detail-dialog-add-source'),
            onPressed: () =>
                Navigator.of(context)
                    .pop(const SourcePickerResult(addSource: true)),
            child: const Text('添加播放来源'),
          ),
        TextButton(
          key: const ValueKey<String>('work-detail-source-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey<String>('work-detail-source-confirm'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.accentColor,
            foregroundColor: tokens.onAccentColor,
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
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
    return InkWell(
      key: ValueKey<String>('work-detail-source-option-${source.sourceId}'),
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      onTap: usable ? () => _chooseSource(source) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? tokens.accentColor.withValues(alpha: 0.14)
              : tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(
            color: selected ? tokens.accentColor : tokens.hairlineBorderColor,
          ),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 16,
              color: selected ? tokens.accentColor : Colors.white54,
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
                      color: usable ? Colors.white : Colors.white38,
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
                      color: usable ? Colors.white60 : Colors.white38,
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
  }
}
