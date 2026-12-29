part of '../playback_osd_overlay.dart';

class DanmakuRefreshFeedback extends StatelessWidget {
  const DanmakuRefreshFeedback({super.key, required this.failed, required this.fallback, required this.added});
  final bool failed, fallback;
  final int added;
  @override
  Widget build(BuildContext context) {
    final text = failed
        ? (fallback ? '暂时无法更新，继续使用已保存的弹幕' : '暂时无法更新，请稍后重试')
        : added > 0
        ? '弹幕已更新，新增 $added 条'
        : '已是最新弹幕';
    return Semantics(
      liveRegion: true,
      child: Text(text, style: TextStyle(color: VelaAppearanceScope.of(context).textPrimaryColor, fontSize: 12)),
    );
  }
}

String danmakuSavedSummary(DateTime time) {
  final age = DateTime.now().difference(time);
  final when = age.inDays > 0
      ? '${age.inDays} 天前'
      : age.inHours > 0
      ? '${age.inHours} 小时前'
      : age.inMinutes > 0
      ? '${age.inMinutes} 分钟前'
      : '刚刚';
  return '离线已保存 · $when更新';
}

Widget _danmakuSegment(
  VelaVisualTokens tokens,
  String label,
  bool active,
  VoidCallback onTap, {
  Key? key,
  double height = 32,
  double fontSize = 12,
}) {
  return Expanded(
    child: VelaFocusableButton(
      onActivate: onTap, selected: active,
      child: GestureDetector(
        key: key,
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: height,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? tokens.accentColor : tokens.controlFillColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? tokens.onAccentColor : tokens.textPrimaryColor,
              fontSize: fontSize,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    ),
  );
}

InputDecoration _danmakuFieldDecoration(VelaVisualTokens tokens, {String? hint}) {
  final border = OutlineInputBorder(
    borderRadius: VelaVisualTokensFlutterX.controlRadius,
    borderSide: BorderSide(color: tokens.hairlineBorderColor),
  );
  return InputDecoration(
    isDense: true,
    filled: true,
    fillColor: tokens.insetSurfaceColor,
    hintText: hint,
    hintStyle: TextStyle(color: tokens.textMutedColor, fontSize: 11.5),
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
    border: border,
    enabledBorder: border,
    focusedBorder: border.copyWith(borderSide: BorderSide(color: tokens.osdAccent)),
  );
}

const _kOsdGlassFill = Color(0x5212151E), _kOsdGlassBorder = Color(0x1FFFFFFF), _kOsdGlassHover = Color(0x22FFFFFF);

class _OsdGlassIconButton extends StatefulWidget {
  const _OsdGlassIconButton({
    super.key, required this.tooltip, required this.icon, required this.onTap,
    this.iconSize = 18, this.active = false, this.embedded = false,
  });
  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final bool active, embedded;
  @override
  State<_OsdGlassIconButton> createState() => _OsdGlassIconButtonState();
}

class _OsdGlassIconButtonState extends State<_OsdGlassIconButton> {
  bool _hovered = false;
  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context), accent = tokens.osdAccent;
    final fill = widget.active
        ? accent.withValues(alpha: _hovered ? 0.28 : 0.20)
        : (_hovered ? _kOsdGlassHover : (widget.embedded ? Colors.transparent : _kOsdGlassFill));
    final color = widget.active
        ? tokens.statusFg(accent)
        : (widget.embedded ? tokens.iconSecondaryColor : tokens.iconPrimaryColor);
    final target = VelaTooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
            width: widget.embedded ? 30 : 34, height: widget.embedded ? 28 : 34,
            margin: widget.embedded ? const EdgeInsets.only(left: 3, right: 2) : null,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl - (widget.embedded ? 2 : 0)),
              border: widget.embedded ? null : Border.all(color: widget.active ? accent.withValues(alpha: 0.42) : _kOsdGlassBorder),
            ),
            child: Icon(widget.icon, size: widget.iconSize, color: color),
          ),
        ),
      ),
    );
    return VelaFocusableButton(onActivate: widget.onTap, selected: widget.active, child: target);
  }
}

class _DanmakuSendCapsule extends StatefulWidget {
  const _DanmakuSendCapsule({
    required this.focusNode, required this.textController, required this.styleActive,
    required this.onOpenStyle, required this.onSubmit,
  });
  final FocusNode focusNode;
  final TextEditingController textController;
  final bool styleActive;
  final VoidCallback onOpenStyle, onSubmit;
  @override
  State<_DanmakuSendCapsule> createState() => _DanmakuSendCapsuleState();
}

class _DanmakuSendCapsuleState extends State<_DanmakuSendCapsule> {
  bool _sendHovered = false;
  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.focusNode, widget.textController]),
      builder: (context, _) {
        final accent = tokens.osdAccent, hasText = widget.textController.text.trim().isNotEmpty;
        final sendAlpha = hasText ? (_sendHovered ? 0.42 : 0.34) : (_sendHovered ? 0.28 : 0.22);
        return Container(
          key: const ValueKey<String>('osd-danmaku-capsule-surface'),
          height: 34,
          decoration: BoxDecoration(
            color: _kOsdGlassFill,
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
            border: Border.all(color: widget.focusNode.hasFocus ? accent.withValues(alpha: 0.55) : _kOsdGlassBorder),
          ),
          child: Row(children: <Widget>[
            _OsdGlassIconButton(
              key: const ValueKey<String>('osd-danmaku-style-toggle'),
              tooltip: '弹幕样式', icon: Icons.format_color_text, iconSize: 16,
              active: widget.styleActive, embedded: true, onTap: widget.onOpenStyle,
            ),
            Expanded(
              child: TextField(
                focusNode: widget.focusNode, controller: widget.textController, cursorColor: accent,
                style: TextStyle(color: tokens.textPrimaryColor, fontSize: 12.5),
                textInputAction: TextInputAction.send, onSubmitted: (_) => widget.onSubmit(),
                decoration: InputDecoration(
                  isDense: true, border: InputBorder.none, hintText: '发条弹幕一起吐槽吧…',
                  hintStyle: TextStyle(color: tokens.textMutedColor, fontSize: 12),
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                ),
              ),
            ),
            VelaFocusableButton(
              onActivate: hasText ? widget.onSubmit : null,
              child: MouseRegion(
                cursor: hasText ? SystemMouseCursors.click : SystemMouseCursors.basic,
                onEnter: (_) => setState(() => _sendHovered = true),
                onExit: (_) => setState(() => _sendHovered = false),
                child: GestureDetector(
                  key: const ValueKey<String>('osd-danmaku-send-button'),
                  excludeFromSemantics: true, behavior: HitTestBehavior.opaque, onTap: widget.onSubmit,
                  child: AnimatedContainer(
                    duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
                    height: 29, margin: const EdgeInsets.all(2.5), padding: const EdgeInsets.symmetric(horizontal: 11),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: sendAlpha),
                      borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl - 2),
                      border: Border.all(color: accent.withValues(alpha: hasText || _sendHovered ? 0.52 : 0.42)),
                    ),
                    child: Text('发送', style: TextStyle(
                      color: hasText || _sendHovered ? tokens.playbackForeground : tokens.textPrimaryColor,
                      fontSize: 12, fontWeight: FontWeight.w600,
                    )),
                  ),
                ),
              ),
            ),
          ]),
        );
      },
    );
  }
}

class _DanmakuSettingsPopover extends StatefulWidget {
  const _DanmakuSettingsPopover({required this.controller, this.onClosePopover});
  final VelaPlayerController controller;
  final VoidCallback? onClosePopover;
  @override
  State<_DanmakuSettingsPopover> createState() => _DanmakuSettingsPopoverState();
}

class _DanmakuSettingsPopoverState extends State<_DanmakuSettingsPopover> {
  VelaVisualTokens get _tokens => VelaAppearanceScope.of(context);
  late final TextEditingController _blockedCtrl = TextEditingController(
    text: widget.controller.danmakuFilterConfig.blockedKeywords.join(', '),
  );
  bool _showAdvanced = false;
  bool _refreshing = false;
  DanmakuRefreshFeedback? _feedback;
  String? _feedbackFor;
  DateTime? get _saved {
    final pipeline = _ctrl.danmakuPipeline;
    return pipeline is VelaDanmakuPipeline && pipeline.hasOfflineArchive ? pipeline.lastRefresh : null;
  }

  Future<void> _refreshSources() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      _feedbackFor = _ctrl.currentItem?.locator;
      _feedback = null;
      final result = await _ctrl.danmakuSessionCoordinator.refreshCurrentDanmaku(reconsiderSparsePool: true);
      _feedback = DanmakuRefreshFeedback(
        failed: result.failed,
        fallback: result.usedFallback,
        added: result.addedEffectiveCount,
      );
    } catch (_) {
      _feedback = DanmakuRefreshFeedback(failed: true, fallback: _saved != null, added: 0);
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

  void _toggleFilter(DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate) {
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
    Widget chip(String label, double value) => _danmakuSegment(
      _tokens, label, (_ctrl.danmakuFontScale - value).abs() < 0.01,
      () => _ctrl.setDanmakuFontScale(value),
      height: 28, fontSize: 11.5,
    );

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
  ) {
    final accent = _tokens.osdAccent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(label, style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 11.5)),
            const Spacer(),
            Text(
              valueText,
              style: TextStyle(
                color: accent,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                fontFeatures: const <ui.FontFeature>[ui.FontFeature.tabularFigures()],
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
              inactiveTrackColor: _tokens.hairlineBorderColor,
              thumbColor: _tokens.textPrimaryColor,
            ),
            child: Slider(value: value.clamp(min, max), min: min, max: max, onChanged: onChanged),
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
    Widget chip(String label, DanmakuDedupStrength value) => _danmakuSegment(
      _tokens, label, active == value,
      () => _setDedupStrength(value),
      key: ValueKey<String>('danmaku-dedup-${value.name}'),
      height: 28, fontSize: 11.5,
    );

    return Column(
      key: const ValueKey<String>('danmaku-dedup-strength'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text('去重强度', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 11.5)),
            const Spacer(),
            Text('精确 · 近重复 · 跨源合并', style: TextStyle(color: _tokens.textMutedColor, fontSize: 10.5)),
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

  Widget _switchRow(String label, bool value, ValueChanged<bool> onChanged) {
    return SizedBox(
      height: 32,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(label, style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
          ),
          Transform.scale(
            scale: 0.72,
            child: Switch(
              value: value,
              activeThumbColor: _tokens.accentColor,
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
        return SingleChildScrollView(child: _showAdvanced ? _buildAdvancedPage() : _buildMainPage());
      },
    );
  }

  Widget _buildMainPage() {
    final filter = _ctrl.danmakuFilterConfig;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          '弹幕样式与过滤',
          style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 13.5, fontWeight: FontWeight.w700),
        ),
        Text('按类型过滤', style: TextStyle(color: _tokens.textMutedColor, fontSize: 11)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _DanmakuFilterChip(
              icon: Icons.swap_horiz_rounded,
              label: '滚动',
              active: filter.showScroll,
              onTap: () => _toggleFilter((config) => config.copyWith(showScroll: !config.showScroll)),
            ),
            _DanmakuFilterChip(
              icon: Icons.push_pin_outlined,
              label: '固定',
              active: filter.showTop || filter.showBottom,
              onTap: () {
                final next = !(filter.showTop || filter.showBottom);
                _toggleFilter((config) => config.copyWith(showTop: next, showBottom: next));
              },
            ),
            _DanmakuFilterChip(
              icon: Icons.palette_outlined,
              label: '彩色',
              active: filter.showColored,
              onTap: () => _toggleFilter((config) => config.copyWith(showColored: !config.showColored)),
            ),
            _DanmakuFilterChip(
              icon: Icons.auto_awesome_outlined,
              label: '高级',
              active: filter.showAdvanced,
              onTap: () => _toggleFilter((config) => config.copyWith(showAdvanced: !config.showAdvanced)),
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
        ),
        _sliderRow(
          '不透明度',
          _ctrl.danmakuOpacity,
          0.15,
          1.0,
          '${(_ctrl.danmakuOpacity * 100).round()}%',
          _ctrl.setDanmakuOpacity,
        ),
        _fontPresets(),
        _sliderRow(
          '弹幕字号',
          _ctrl.danmakuFontScale,
          0.3,
          2.0,
          '${(_ctrl.danmakuFontScale * 100).round()}%',
          _ctrl.setDanmakuFontScale,
        ),
        _sliderRow(
          '弹幕速度',
          _ctrl.danmakuScrollSpeed,
          0.5,
          2.0,
          _speedLabel(_ctrl.danmakuScrollSpeed),
          _ctrl.setDanmakuScrollSpeed,
        ),
        _switchRow('弹幕随屏幕缩放', _ctrl.danmakuScaleWithScreen, _ctrl.setDanmakuScaleWithScreen),
        _switchRow('防挡字幕', _ctrl.danmakuAvoidSubtitles, _ctrl.setDanmakuAvoidSubtitles),
        const SizedBox(height: 4),
        TextField(
          controller: _blockedCtrl,
          cursorColor: _tokens.osdAccent,
          style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 12),
          textInputAction: TextInputAction.done,
          onSubmitted: _applyBlockedKeywords,
          decoration: _danmakuFieldDecoration(_tokens, hint: '屏蔽词（逗号分隔，回车生效）'),
        ),
        Divider(color: _tokens.hairlineBorderColor, height: 14),
        InkWell(
          borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          onTap: () => setState(() => _showAdvanced = true),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text('高级设置', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
                ),
                Icon(Icons.chevron_right_rounded, size: 18, color: _tokens.textMutedColor),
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
    bool isRemote(DanmakuSourceInfo source) => source.sourceId == 'danmu_api' || source.sourceId == supplement;
    final remote = sources.where(isRemote).toList();
    final active = remote.where((s) => s.enabled && s.commentCount > 0).length;
    final alignment = _ctrl.danmakuAlignmentResults[supplement];
    final pending =
        remote.any((s) => s.sourceId == supplement && !s.enabled) &&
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
                icon: Icon(Icons.chevron_left_rounded, size: 20, color: _tokens.textPrimaryColor),
                onPressed: () => setState(() => _showAdvanced = false),
              ),
            ),
            const SizedBox(width: 2),
            Text(
              '更多弹幕设置',
              style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 13.5, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        Divider(color: _tokens.hairlineBorderColor, height: 14),
        Text('弹幕字体', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            Expanded(
              child: Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: _tokens.insetSurfaceColor,
                  borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                  border: Border.all(color: _tokens.hairlineBorderColor),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: fontValue,
                    dropdownColor: _tokens.surfaceColor,
                    borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
                    icon: Icon(Icons.arrow_drop_down_rounded, color: _tokens.textSecondaryColor, size: 18),
                    style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 12),
                    items: _fontOptions.entries
                        .map(
                          (entry) => DropdownMenuItem<String>(
                            value: entry.value,
                            child: Text(entry.key, style: TextStyle(fontFamily: entry.value)),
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
              activeColor: _tokens.osdAccent,
              checkColor: _tokens.onAccentColor,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (value) {
                _ctrl.setDanmakuBold(value ?? true);
                setState(() {});
              },
            ),
            Text('粗体', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
          ],
        ),
        const SizedBox(height: 12),
        Text('描边类型', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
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
            foregroundColor: _tokens.textSecondaryColor,
            side: BorderSide(color: _tokens.hairlineBorderColor),
            minimumSize: const Size.fromHeight(34),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl)),
          ),
          child: const Text('恢复默认设置', style: TextStyle(fontSize: 12)),
        ),
        Divider(color: _tokens.hairlineBorderColor, height: 20),
        if (_saved case final time?)
          Text(danmakuSavedSummary(time), style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
        if (_feedback != null && _feedbackFor == _ctrl.currentItem?.locator) _feedback!,
        Row(
          children: [
            Text('弹幕源配置', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
            const Spacer(),
            if (remote.any((s) => s.sourceId == 'danmu_api' && s.enabled))
              IconButton(
                tooltip: '更新弹幕',
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                onPressed: _refreshing ? null : _refreshSources,
                icon: _refreshing
                    ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.5))
                    : Icon(Icons.refresh_rounded, color: _tokens.textSecondaryColor),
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
              style: _tokens.workspaceActionStyle,
              child: const Text('搜索绑定', style: TextStyle(fontSize: 11.5)),
            ),
            TextButton(
              onPressed: () => unawaited(_importLocalDanmaku()),
              style: _tokens.workspaceActionStyle,
              child: const Text('导入 XML/JSON', style: TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
        if (_ctrl.danmakuSources.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('暂无已挂载弹幕（发送或拖拽 .xml/.json 即可叠加）', style: TextStyle(color: _tokens.textMutedColor, fontSize: 11)),
          )
        else ...[
          if (remote.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                'Vela 聚合弹幕 · ${active > 1 ? '已融合 $active 个来源' : '已启用 $active 个来源'}',
                style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 12),
              ),
            ),
          for (final source in [...remote, ...sources.where((s) => !isRemote(s))])
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _tokens.controlFillColor,
                borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
              ),
              child: Row(
                children: <Widget>[
                  Checkbox(
                    value: source.enabled,
                    activeColor: _tokens.osdAccent,
                    checkColor: _tokens.onAccentColor,
                    onChanged: (v) => unawaited(_ctrl.toggleSourceEnabled(source.sourceId, v ?? true)),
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
                            style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 11.5),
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
                              color: pending ? _tokens.osdWarning : _tokens.textSecondaryColor,
                              fontSize: 10.5,
                            ),
                          ),
                        Text(
                          '${source.commentCount} 条 · 偏移 ${(source.offset.inMilliseconds / 1000).toStringAsFixed(1)}s',
                          style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 10.5),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '提前 0.5 秒',
                    icon: Icon(Icons.remove, size: 14, color: _tokens.textSecondaryColor),
                    onPressed: () =>
                        unawaited(_ctrl.adjustSourceOffset(source.sourceId, const Duration(milliseconds: -500))),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '延后 0.5 秒',
                    icon: Icon(Icons.add, size: 14, color: _tokens.textSecondaryColor),
                    onPressed: () =>
                        unawaited(_ctrl.adjustSourceOffset(source.sourceId, const Duration(milliseconds: 500))),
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

  Widget _strokeChoice(String label, DanmakuStrokeStyle style, DanmakuStrokeStyle current) {
    return _danmakuSegment(_tokens, label, current == style, () {
      _ctrl.setDanmakuStrokeStyle(style);
      setState(() {});
    });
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
  VelaVisualTokens get _tokens => VelaAppearanceScope.of(context);
  late final TextEditingController _hexCtrl = TextEditingController(text: _hex(widget.colorArgb));
  final FocusNode _hexFocus = FocusNode();
  static const List<int> _palette = <int>[
    0xFFFF5D5D, 0xFFFF9F43, 0xFFFFD93D, 0xFFFFF066, 0xFFB8E986, 0xFF7ED321, 0xFF50E3C2, 0xFF00AEEC,
    0xFF4A90E2, 0xFF9013FE, 0xFFFF69B4, 0xFFFB7299, 0xFFFFFFFF, 0xFFBFBFBF, 0xFF7F7F7F, 0xFF000000,
  ];
  static String _hex(int argb) => '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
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
        Text('字号', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _danmakuSegment(_tokens, '小', widget.fontSize <= 20, () => widget.onFontSize(18)),
            const SizedBox(width: 8),
            _danmakuSegment(_tokens, '标准', widget.fontSize > 20, () => widget.onFontSize(25)),
          ],
        ),
        const SizedBox(height: 14),
        Text('模式', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _modeTile('滚动', Icons.swap_horiz_rounded, DanmakuMode.scrollRtl),
            const SizedBox(width: 8),
            _modeTile('顶部', Icons.vertical_align_top_rounded, DanmakuMode.topFixed),
            const SizedBox(width: 8),
            _modeTile('底部', Icons.vertical_align_bottom_rounded, DanmakuMode.bottomFixed),
          ],
        ),
        const SizedBox(height: 14),
        Text('颜色', style: TextStyle(color: _tokens.textSecondaryColor, fontSize: 12)),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            SizedBox(
              width: 110,
              height: 32,
              child: Focus(
                onKeyEvent: (node, event) =>
                    event is KeyDownEvent ? KeyEventResult.handled : KeyEventResult.ignored,
                child: TextField(
                  focusNode: _hexFocus,
                  controller: _hexCtrl,
                  cursorColor: _tokens.osdAccent,
                  style: TextStyle(color: _tokens.textPrimaryColor, fontSize: 12),
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _applyHex(),
                  onTapOutside: (_) => _applyHex(),
                  decoration: _danmakuFieldDecoration(_tokens),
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
                border: Border.all(color: _tokens.iconMutedColor),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(spacing: 7, runSpacing: 7, children: _palette.map(_swatch).toList(growable: false)),
      ],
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
            color: active ? _tokens.accentColor : _tokens.controlFillColor,
            borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 18, color: active ? _tokens.onAccentColor : _tokens.iconSecondaryColor),
              const SizedBox(height: 2),
              Text(
                label,
                style: TextStyle(
                  color: active ? _tokens.onAccentColor : _tokens.textSecondaryColor,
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
            color: selected ? _tokens.osdAccent : _tokens.hairlineBorderColor,
            width: selected ? 2 : 1,
          ),
        ),
      ),
    );
  }
}

class _DanmakuFilterChip extends StatelessWidget {
  const _DanmakuFilterChip({required this.icon, required this.label, required this.active, this.onTap});
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final badge = tokens.statusColors(tokens.accentColor);
    final chip = InkWell(
      borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
      onTap: onTap,
      child: AnimatedContainer(
        duration: tokens.effectiveDuration(const Duration(milliseconds: 160)),
        curve: Curves.easeOutCubic,
        width: 56,
        padding: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: active ? badge.bg : tokens.controlFillColor,
          borderRadius: BorderRadius.circular(VelaVisualTokens.radiusControl),
          border: Border.all(color: active ? badge.border : tokens.hairlineBorderColor),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 16, color: active ? badge.fg : tokens.iconSecondaryColor),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                color: active ? badge.fg : tokens.textSecondaryColor,
                fontSize: 10.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
    return Semantics(selected: active, enabled: onTap != null, button: true, child: chip);
  }
}
