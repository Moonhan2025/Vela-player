part of '../playback_osd_overlay.dart';

class _DanmakuSendCapsule extends StatelessWidget {
  const _DanmakuSendCapsule({
    required this.focusNode,
    required this.textController,
    required this.styleActive,
    required this.onOpenStyle,
    required this.onSubmit,
  });

  final FocusNode focusNode;
  final TextEditingController textController;
  final bool styleActive;
  final VoidCallback onOpenStyle;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return Container(
      height: 34,
      decoration: BoxDecoration(
        color: const Color(0x660B0D12),
        borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
        border: Border.all(
          color: focusNode.hasFocus
              ? accent.withAlpha(0xAA)
              : const Color(0x22FFFFFF),
        ),
      ),
      child: Row(
        children: <Widget>[
          VelaInteractiveIconButton(
            tooltip: '弹幕样式',
            icon: Icons.format_color_text,
            iconSize: 16,
            active: styleActive,
            padding: const EdgeInsets.all(8),
            onTap: onOpenStyle,
          ),
          Expanded(
            child: TextField(
              focusNode: focusNode,
              controller: textController,
              style: const TextStyle(color: Colors.white, fontSize: 12.5),
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => onSubmit(),
              decoration: const InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: '发条弹幕一起吐槽吧…',
                hintStyle: TextStyle(color: Colors.white38, fontSize: 12),
                contentPadding: EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          GestureDetector(
            onTap: onSubmit,
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.horizontal(
                  right: Radius.circular(VelaVisualTokens.radiusControl),
                ),
              ),
              alignment: Alignment.center,
              child: const Text(
                '发送',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DanmakuSettingsPopover extends StatefulWidget {
  const _DanmakuSettingsPopover({
    required this.controller,
    this.onClosePopover,
  });

  final VelaPlayerController controller;
  final VoidCallback? onClosePopover;

  @override
  State<_DanmakuSettingsPopover> createState() =>
      _DanmakuSettingsPopoverState();
}

class _DanmakuSettingsPopoverState extends State<_DanmakuSettingsPopover> {
  Color get _accent => VelaAppearanceScope.of(context).accentColor;

  late final TextEditingController _blockedCtrl = TextEditingController(
    text: widget.controller.danmakuFilterConfig.blockedKeywords.join(', '),
  );
  bool _showAdvanced = false;
  bool _refreshing = false;

  Future<void> _refreshSources() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await _ctrl.danmakuSessionCoordinator.refreshCurrentDanmaku(
        reconsiderSparsePool: true,
      );
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  static const Map<String, String> _fontOptions = <String, String>{
    '黑体': 'Microsoft YaHei',
    '宋体': 'SimSun',
    '楷体': 'KaiTi',
    '仿宋': 'FangSong',
  };

  VelaPlayerController get _ctrl => widget.controller;

  @override
  void dispose() {
    _blockedCtrl.dispose();
    super.dispose();
  }

  void _toggleFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) {
    unawaited(_ctrl.updateDanmakuFilter(mutate));
  }

  void _applyBlockedKeywords(String raw) {
    final keywords = raw
        .split(RegExp(r'[,，;\s]+'))
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
    _toggleFilter((config) => config.copyWith(blockedKeywords: keywords));
  }

  static String _speedLabel(double speed) {
    if (speed < 0.85) return '慢';
    if (speed > 1.2) return '快';
    return '适中';
  }

  Widget _fontPresets() {
    Widget chip(String label, double value) {
      final active = (_ctrl.danmakuFontScale - value).abs() < 0.01;
      return Expanded(
        child: GestureDetector(
          onTap: () => _ctrl.setDanmakuFontScale(value),
          child: Container(
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? _accent : const Color(0xFF2A2C33),
              borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: active ? Colors.white : Colors.white70,
                fontSize: 11.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: <Widget>[
          chip('小', 0.75),
          const SizedBox(width: 6),
          chip('标准', 1.0),
          const SizedBox(width: 6),
          chip('大', 1.5),
        ],
      ),
    );
  }

  Widget _sliderRow(
    String label,
    double value,
    double min,
    double max,
    String valueText,
    ValueChanged<double> onChanged,
    Color accent,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 11.5),
            ),
            const Spacer(),
            Text(
              valueText,
              style: TextStyle(
                color: accent,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                fontFeatures: const <ui.FontFeature>[
                  ui.FontFeature.tabularFigures(),
                ],
              ),
            ),
          ],
        ),
        SizedBox(
          height: 28,
          child: SliderTheme(
            data: SliderThemeData(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: SliderComponentShape.noOverlay,
              activeTrackColor: accent,
              inactiveTrackColor: const Color(0x33FFFFFF),
              thumbColor: Colors.white,
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }

  /// Three-way dedup aggressiveness for the pipeline's exact / near-duplicate /
  /// cross-source layers. Tapping routes through
  /// [VelaPlayerController.setDanmakuDedupStrength] so the legacy
  /// `deduplicate` flag and `dedupStrength` stay consistent.
  void _setDedupStrength(DanmakuDedupStrength strength) {
    if (_ctrl.danmakuDedupStrength == strength) return;
    unawaited(_ctrl.setDanmakuDedupStrength(strength));
  }

  Widget _dedupStrengthPresets() {
    final active = _ctrl.danmakuDedupStrength;
    Widget chip(String label, DanmakuDedupStrength value) {
      final isActive = active == value;
      return Expanded(
        child: GestureDetector(
          key: ValueKey<String>('danmaku-dedup-${value.name}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _setDedupStrength(value),
          child: Container(
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: isActive
                  ? _accent
                  : const Color(0xFF2A2C33),
              borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: isActive ? Colors.white : Colors.white70,
                fontSize: 11.5,
                fontWeight: isActive ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      key: const ValueKey<String>('danmaku-dedup-strength'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Row(
          children: <Widget>[
            Text(
              '去重强度',
              style: TextStyle(color: Colors.white70, fontSize: 11.5),
            ),
            Spacer(),
            Text(
              '精确 · 近重复 · 跨源合并',
              style: TextStyle(color: Colors.white38, fontSize: 10.5),
            ),
          ],
        ),
        const SizedBox(height: 5),
        Row(
          children: <Widget>[
            chip('关闭', DanmakuDedupStrength.off),
            const SizedBox(width: 6),
            chip('标准', DanmakuDedupStrength.standard),
            const SizedBox(width: 6),
            chip('强力', DanmakuDedupStrength.aggressive),
          ],
        ),
      ],
    );
  }

  Widget _switchRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged,
  ) {
    return SizedBox(
      height: 32,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
          Transform.scale(
            scale: 0.72,
            child: Switch(
              value: value,
              activeThumbColor: _accent,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _ctrl.danmakuSettingsChanges,
      builder: (context, _) {
        return SingleChildScrollView(
          child: _showAdvanced ? _buildAdvancedPage() : _buildMainPage(),
        );
      },
    );
  }

  Widget _buildMainPage() {
    final filter = _ctrl.danmakuFilterConfig;
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Text(
            '弹幕样式与过滤',
            style: TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const Text(
            '按类型过滤',
            style: TextStyle(color: Colors.white38, fontSize: 11),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              _DanmakuFilterChip(
                icon: Icons.swap_horiz_rounded,
                label: '滚动',
                active: filter.showScroll,
                onTap: () => _toggleFilter(
                  (config) => config.copyWith(showScroll: !config.showScroll),
                ),
              ),
              _DanmakuFilterChip(
                icon: Icons.push_pin_outlined,
                label: '固定',
                active: filter.showTop || filter.showBottom,
                onTap: () {
                  final next = !(filter.showTop || filter.showBottom);
                  _toggleFilter(
                    (config) =>
                        config.copyWith(showTop: next, showBottom: next),
                  );
                },
              ),
              _DanmakuFilterChip(
                icon: Icons.palette_outlined,
                label: '彩色',
                active: filter.showColored,
                onTap: () => _toggleFilter(
                  (config) =>
                      config.copyWith(showColored: !config.showColored),
                ),
              ),
              _DanmakuFilterChip(
                icon: Icons.auto_awesome_outlined,
                label: '高级',
                active: filter.showAdvanced,
                onTap: () => _toggleFilter(
                  (config) =>
                      config.copyWith(showAdvanced: !config.showAdvanced),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _dedupStrengthPresets(),
          const SizedBox(height: 2),
          _sliderRow(
            '显示区域',
            _ctrl.danmakuDisplayArea,
            0.25,
            0.85,
            '${(_ctrl.danmakuDisplayArea * 100).round()}%',
            _ctrl.setDanmakuDisplayArea,
            _accent,
          ),
          _sliderRow(
            '不透明度',
            _ctrl.danmakuOpacity,
            0.15,
            1.0,
            '${(_ctrl.danmakuOpacity * 100).round()}%',
            _ctrl.setDanmakuOpacity,
            _accent,
          ),
          _fontPresets(),
          _sliderRow(
            '弹幕字号',
            _ctrl.danmakuFontScale,
            0.3,
            2.0,
            '${(_ctrl.danmakuFontScale * 100).round()}%',
            _ctrl.setDanmakuFontScale,
            _accent,
          ),
          _sliderRow(
            '弹幕速度',
            _ctrl.danmakuScrollSpeed,
            0.5,
            2.0,
            _speedLabel(_ctrl.danmakuScrollSpeed),
            _ctrl.setDanmakuScrollSpeed,
            _accent,
          ),
          _switchRow(
            '弹幕随屏幕缩放',
            _ctrl.danmakuScaleWithScreen,
            _ctrl.setDanmakuScaleWithScreen,
          ),
          _switchRow(
            '防挡字幕',
            _ctrl.danmakuAvoidSubtitles,
            _ctrl.setDanmakuAvoidSubtitles,
          ),
          const SizedBox(height: 4),
          TextField(
            controller: _blockedCtrl,
            style: const TextStyle(color: Colors.white, fontSize: 12),
            textInputAction: TextInputAction.done,
            onSubmitted: _applyBlockedKeywords,
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: const Color(0xFF0D0F14),
              hintText: '屏蔽词（逗号分隔，回车生效）',
              hintStyle: const TextStyle(color: Colors.white38, fontSize: 11.5),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                borderSide: const BorderSide(color: Color(0x22FFFFFF)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                borderSide: const BorderSide(color: Color(0x22FFFFFF)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                borderSide: BorderSide(color: _accent),
              ),
            ),
          ),
          const Divider(color: Colors.white12, height: 14),
          InkWell(
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
            onTap: () => setState(() => _showAdvanced = true),
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '高级设置',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: Colors.white38,
                  ),
                ],
              ),
            ),
          ),
        ],
    );
  }

  Widget _buildAdvancedPage() {
    final stroke = _ctrl.danmakuStrokeStyle;
    const supplement = VelaDanmakuPipeline.supplementalSourceId;
    final sources = _ctrl.danmakuSources;
    bool isRemote(DanmakuSourceInfo source) =>
        source.sourceId == 'danmu_api' || source.sourceId == supplement;
    final remote = sources.where(isRemote).toList();
    final active = remote.where((s) => s.enabled && s.commentCount > 0).length;
    final alignment = _ctrl.danmakuAlignmentResults[supplement];
    final pending = remote.any((s) => s.sourceId == supplement && !s.enabled) &&
        (alignment == null ||
            alignment.reason != null ||
            (!_ctrl.danmakuFilterConfig.autoAlignEnabled && alignment.suggestedOffsetMs != 0));
    String sourceTitle(DanmakuSourceInfo source) {
      final provider = switch (source.sourceId) {
        'danmu_api' => '主源',
        VelaDanmakuPipeline.supplementalSourceId => '补充源',
        _ => source.providerName,
      };
      return '$provider · ${source.label}';
    }

    final fontValue = _fontOptions.containsValue(_ctrl.danmakuFontFamily)
        ? _ctrl.danmakuFontFamily
        : _fontOptions.values.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            SizedBox(
              width: 24,
              height: 24,
              child: IconButton(
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                icon: const Icon(
                  Icons.chevron_left_rounded,
                  size: 20,
                  color: Colors.white,
                ),
                onPressed: () => setState(() => _showAdvanced = false),
              ),
            ),
            const SizedBox(width: 2),
            const Text(
              '更多弹幕设置',
              style: TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const Divider(color: Colors.white12, height: 14),
        const Text(
          '弹幕字体',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            Expanded(
              child: Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF0D0F14),
                  borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                  border: Border.all(color: const Color(0x22FFFFFF)),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: fontValue,
                    dropdownColor: const Color(0xFF14161D),
                    borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                    icon: const Icon(
                      Icons.arrow_drop_down_rounded,
                      color: Colors.white54,
                      size: 18,
                    ),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                    ),
                    items: _fontOptions.entries
                        .map(
                          (entry) => DropdownMenuItem<String>(
                            value: entry.value,
                            child: Text(
                              entry.key,
                              style: TextStyle(fontFamily: entry.value),
                            ),
                          ),
                        )
                        .toList(growable: false),
                    onChanged: (value) {
                      if (value == null) return;
                      _ctrl.setDanmakuFontFamily(value);
                      setState(() {});
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Checkbox(
              value: _ctrl.danmakuBold,
              activeColor: _accent,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (value) {
                _ctrl.setDanmakuBold(value ?? true);
                setState(() {});
              },
            ),
            const Text(
              '粗体',
              style: TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const Text(
          '描边类型',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _strokeChoice('重墨', DanmakuStrokeStyle.heavy, stroke),
            const SizedBox(width: 6),
            _strokeChoice('描边', DanmakuStrokeStyle.outline, stroke),
            const SizedBox(width: 6),
            _strokeChoice('45°投影', DanmakuStrokeStyle.shadow45, stroke),
            const SizedBox(width: 6),
            _strokeChoice('无', DanmakuStrokeStyle.none, stroke),
          ],
        ),
        const SizedBox(height: 16),
        OutlinedButton(
          onPressed: () {
            _ctrl.resetDanmakuStyleDefaults();
            setState(() {});
          },
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white70,
            side: const BorderSide(color: Color(0x33FFFFFF)),
            minimumSize: const Size.fromHeight(34),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
            ),
          ),
          child: const Text('恢复默认设置', style: TextStyle(fontSize: 12)),
        ),
        const Divider(color: Colors.white12, height: 20),
        Row(
          children: [
            const Text(
              '弹幕源配置',
              style: TextStyle(color: Colors.white70, fontSize: 12),
            ),
            const Spacer(),
            if (remote.any((s) => s.sourceId == 'danmu_api' && s.enabled))
              IconButton(
                tooltip: '重新获取弹幕',
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                onPressed: _refreshing ? null : _refreshSources,
                icon: _refreshing
                    ? const SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(strokeWidth: 1.5),
                      )
                    : const Icon(Icons.refresh_rounded, color: Colors.white70),
              ),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          children: <Widget>[
            TextButton(
              onPressed: () {
                widget.onClosePopover?.call();
                _ctrl.openManualDanmakuSearch();
              },
              child: const Text('搜索绑定', style: TextStyle(fontSize: 11.5)),
            ),
            TextButton(
              onPressed: () => unawaited(_importLocalDanmaku()),
              child:
                  const Text('导入 XML/JSON', style: TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
        if (_ctrl.danmakuSources.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text(
              '暂无已挂载弹幕（发送或拖拽 .xml/.json 即可叠加）',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
          )
        else ...[
          if (remote.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                'Vela 聚合弹幕 · ${active > 1 ? '已融合 $active 个来源' : '已启用 $active 个来源'}',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          for (final source in [...remote, ...sources.where((s) => !isRemote(s))])
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0x14FFFFFF),
                borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
              ),
              child: Row(
                children: <Widget>[
                  Checkbox(
                    value: source.enabled,
                    activeColor: _accent,
                    onChanged: (v) => unawaited(
                      _ctrl.toggleSourceEnabled(
                        source.sourceId,
                        v ?? true,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Tooltip(
                          message: sourceTitle(source),
                          child: Text(
                            sourceTitle(source),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                        if (source.sourceId == supplement)
                          Text(
                            pending
                                ? '时间轴待确认，未启用。核对后勾选或搜索绑定'
                                : !source.enabled
                                    ? '未启用'
                                    : alignment?.autoApplied == true
                                        ? '时间轴已自动对齐'
                                        : '已启用，请核对时间轴',
                            style: TextStyle(
                              color: pending ? const Color(0xFFFFCF86) : Colors.white70,
                              fontSize: 10.5,
                            ),
                          ),
                        Text(
                          '${source.commentCount} 条 · 偏移 ${(source.offset.inMilliseconds / 1000).toStringAsFixed(1)}s',
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 10.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '提前 0.5 秒',
                    icon: const Icon(
                      Icons.remove,
                      size: 14,
                      color: Colors.white70,
                    ),
                    onPressed: () => unawaited(
                      _ctrl.adjustSourceOffset(
                        source.sourceId,
                        const Duration(milliseconds: -500),
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '延后 0.5 秒',
                    icon: const Icon(
                      Icons.add,
                      size: 14,
                      color: Colors.white70,
                    ),
                    onPressed: () => unawaited(
                      _ctrl.adjustSourceOffset(
                        source.sourceId,
                        const Duration(milliseconds: 500),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Future<void> _importLocalDanmaku() async {
    final picked = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(label: '弹幕文件', extensions: <String>['xml', 'json']),
      ],
    );
    if (picked == null) return;
    final pipeline = _ctrl.danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.attachLocalDanmakuFile(picked.path);
    }
  }

  Widget _strokeChoice(
    String label,
    DanmakuStrokeStyle style,
    DanmakuStrokeStyle current,
  ) {
    final active = current == style;
    return Expanded(
      child: GestureDetector(
        onTap: () {
          _ctrl.setDanmakuStrokeStyle(style);
          setState(() {});
        },
        child: Container(
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? _accent : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 12,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}

/// Bilibili-style outbound danmaku style card: font size, mode and color.
class _SendStylePopover extends StatefulWidget {
  const _SendStylePopover({
    required this.fontSize,
    required this.mode,
    required this.colorArgb,
    required this.onFontSize,
    required this.onMode,
    required this.onColor,
  });

  final double fontSize;
  final DanmakuMode mode;
  final int colorArgb;
  final ValueChanged<double> onFontSize;
  final ValueChanged<DanmakuMode> onMode;
  final ValueChanged<int> onColor;

  @override
  State<_SendStylePopover> createState() => _SendStylePopoverState();
}

class _SendStylePopoverState extends State<_SendStylePopover> {
  Color get _accent => VelaAppearanceScope.of(context).accentColor;

  late final TextEditingController _hexCtrl =
      TextEditingController(text: _hex(widget.colorArgb));
  final FocusNode _hexFocus = FocusNode();

  static const List<int> _palette = <int>[
    0xFFFF5D5D,
    0xFFFF9F43,
    0xFFFFD93D,
    0xFFFFF066,
    0xFFB8E986,
    0xFF7ED321,
    0xFF50E3C2,
    0xFF00AEEC,
    0xFF4A90E2,
    0xFF9013FE,
    0xFFFF69B4,
    0xFFFB7299,
    0xFFFFFFFF,
    0xFFBFBFBF,
    0xFF7F7F7F,
    0xFF000000,
  ];

  static String _hex(int argb) =>
      '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  @override
  void didUpdateWidget(covariant _SendStylePopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.colorArgb != oldWidget.colorArgb && !_hexFocus.hasFocus) {
      _hexCtrl.text = _hex(widget.colorArgb);
    }
  }

  @override
  void dispose() {
    _hexCtrl.dispose();
    _hexFocus.dispose();
    super.dispose();
  }

  void _applyHex() {
    var raw = _hexCtrl.text.trim();
    if (raw.startsWith('#')) raw = raw.substring(1);
    final value = raw.length == 6 ? int.tryParse(raw, radix: 16) : null;
    if (value == null) {
      _hexCtrl.text = _hex(widget.colorArgb);
      return;
    }
    widget.onColor(0xFF000000 | value);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const Text(
          '字号',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _segment('小', widget.fontSize <= 20, () => widget.onFontSize(18)),
            const SizedBox(width: 8),
            _segment('标准', widget.fontSize > 20, () => widget.onFontSize(25)),
          ],
        ),
        const SizedBox(height: 14),
        const Text(
          '模式',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _modeTile('滚动', Icons.swap_horiz_rounded, DanmakuMode.scrollRtl),
            const SizedBox(width: 8),
            _modeTile(
              '顶部',
              Icons.vertical_align_top_rounded,
              DanmakuMode.topFixed,
            ),
            const SizedBox(width: 8),
            _modeTile(
              '底部',
              Icons.vertical_align_bottom_rounded,
              DanmakuMode.bottomFixed,
            ),
          ],
        ),
        const SizedBox(height: 14),
        const Text(
          '颜色',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            SizedBox(
              width: 110,
              height: 32,
              child: Focus(
                onKeyEvent: (node, event) => event is KeyDownEvent
                    ? KeyEventResult.handled
                    : KeyEventResult.ignored,
                child: TextField(
                focusNode: _hexFocus,
                controller: _hexCtrl,
                style: const TextStyle(color: Colors.white, fontSize: 12),
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _applyHex(),
                onTapOutside: (_) => _applyHex(),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFF0D0F14),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 9,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                    borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                    borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                    borderSide: BorderSide(color: _accent),
                  ),
                ),
              ),
              ),
            ),
            const SizedBox(width: 10),
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: Color(widget.colorArgb),
                borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                border: Border.all(color: const Color(0x4DFFFFFF)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: _palette.map(_swatch).toList(growable: false),
        ),
      ],
    );
  }

  Widget _segment(String label, bool active, VoidCallback onTap) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? _accent : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 12,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _modeTile(String label, IconData icon, DanmakuMode mode) {
    final active = widget.mode == mode;
    return Expanded(
      child: GestureDetector(
        onTap: () => widget.onMode(mode),
        child: Container(
          height: 52,
          decoration: BoxDecoration(
            color: active ? _accent : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(
                icon,
                size: 18,
                color: active ? Colors.white : Colors.white60,
              ),
              const SizedBox(height: 2),
              Text(
                label,
                style: TextStyle(
                  color: active ? Colors.white : Colors.white70,
                  fontSize: 11,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _swatch(int argb) {
    final selected = (argb & 0xFFFFFF) == (widget.colorArgb & 0xFFFFFF);
    return GestureDetector(
      onTap: () {
        _hexCtrl.text = _hex(argb);
        widget.onColor(0xFF000000 | argb);
      },
      child: Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: Color(argb),
          borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          border: Border.all(
            color: selected ? Colors.white : const Color(0x33FFFFFF),
            width: selected ? 2 : 1,
          ),
        ),
      ),
    );
  }
}

class _DanmakuFilterChip extends StatelessWidget {
  const _DanmakuFilterChip({
    required this.icon,
    required this.label,
    required this.active,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return InkWell(
      borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        width: 56,
        padding: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: active ? accent.withAlpha(0x2E) : const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          border: Border.all(
            color: active ? accent.withAlpha(0xAA) : const Color(0x18FFFFFF),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              icon,
              size: 16,
              color: active ? accent : Colors.white60,
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                color: active ? Colors.white : Colors.white60,
                fontSize: 10.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
