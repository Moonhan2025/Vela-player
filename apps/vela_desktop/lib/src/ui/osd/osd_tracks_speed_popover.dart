part of '../playback_osd_overlay.dart';

class _TracksPopover extends StatefulWidget {
  const _TracksPopover({
    required this.controller,
  });

  final VelaPlayerController controller;

  @override
  State<_TracksPopover> createState() => _TracksPopoverState();
}

class _TracksPopoverState extends State<_TracksPopover> {
  /// mpv's live `sid`, read once when the menu opens (M4.2 read-only API).
  ///
  /// mpv auto-selects a subtitle track at load, but the frozen `TrackInfo`
  /// snapshot can still carry `isSelected: false` for every track, so the menu
  /// used to open with no check mark at all. `sid` is the authoritative source;
  /// [null] means "not resolved yet / 'auto'" and the UI falls back to the
  /// [TrackInfo.isSelected] snapshot.
  String? _engineSid;
  bool _sidResolved = false;
  double? _dragScale;
  double? _dragPosition;

  VelaPlayerController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    unawaited(_syncSubtitleSelection());
  }

  Future<void> _syncSubtitleSelection() async {
    final raw = await _controller.readSubtitleSelection();
    if (!mounted || raw == null) return;
    // The round-trip may outlive the selection it was meant to describe: a
    // quick episode switch or a click on a subtitle tile records a fresher
    // optimistic value while this read was in flight. Re-checking
    // [_sidResolved] after the await keeps that stale sid from clobbering the
    // newer pick (first real resolve still wins when nothing raced it).
    if (_sidResolved) return;
    setState(() {
      _engineSid = raw.trim().toLowerCase();
      _sidResolved = true;
    });
  }

  /// Normalized `sid`, or [null] when the engine value is unusable.
  String? get _resolvedSid {
    if (!_sidResolved) return null;
    final sid = _engineSid;
    if (sid == null || sid == 'auto') return null;
    return sid;
  }

  /// `sid` 'no' / '0' / empty means no subtitle track is active.
  bool _isSubtitleOff(List<TrackInfo> subTracks) {
    final sid = _resolvedSid;
    if (sid == null) return subTracks.every((t) => !t.isSelected);
    return sid.isEmpty || sid == 'no' || sid == '0';
  }

  bool _isSubtitleTrackSelected(TrackInfo track) {
    final sid = _resolvedSid;
    if (sid == null) return track.isSelected;
    return track.id.trim().toLowerCase() == sid;
  }

  /// Optimistic local echo so one click visibly moves the check mark even
  /// before the backend round-trips. `null` drops back to track state (used for
  /// external `uri:` subtitles, which no listed track id can match).
  void _rememberSubtitleSelection(String? sid) {
    setState(() {
      _engineSid = sid?.trim().toLowerCase();
      _sidResolved = sid != null;
    });
  }

  void _selectSubtitle(String trackId) {
    _rememberSubtitleSelection(trackId);
    unawaited(_controller.selectTrack(TrackType.subtitle, trackId));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      _controller,
      _controller.secondarySubtitleTrackIdNotifier,
      _controller.playbackPreferencesNotifier,
      _controller.subDelaySecondsListenable,
    ]),
    builder: (context, _) => _buildMenu(context),
  );

  Widget _buildMenu(BuildContext context) {
    final controller = _controller;
    final accent = VelaAppearanceScope.of(context).accentColor;
    final state = controller.playbackState;
    final audioTracks =
        state.tracks.where((t) => t.type == TrackType.audio).toList();
    final subTracks =
        state.tracks.where((t) => t.type == TrackType.subtitle).toList();

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Text(
            '音轨',
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          if (audioTracks.isEmpty)
            const Text('无可选音轨', style: TextStyle(color: Colors.white38, fontSize: 11.5))
          else
            for (final t in audioTracks)
              _TrackOptionTile(
                title: _trackLabel(t),
                selected: t.isSelected,
                onTap: () => unawaited(controller.selectTrack(TrackType.audio, t.id)),
              ),
          const Divider(color: Colors.white12, height: 18),
          Row(
            children: <Widget>[
              const Expanded(
                child: Text(
                  '字幕',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              TextButton(
                onPressed: () async {
                  final picked = await openFile(
                    acceptedTypeGroups: const <XTypeGroup>[
                      XTypeGroup(
                        label: '字幕文件',
                        extensions: <String>['ass', 'ssa', 'srt', 'vtt'],
                      ),
                    ],
                  );
                  if (picked != null) {
                    // The native picker outlives the card: the popover may
                    // already be gone (Escape / outside click) when it
                    // returns, and writing state then would throw.
                    if (!mounted) return;
                    // No listed track id can match the injected `uri:` track, so
                    // drop back to the backend snapshot instead of faking a sid.
                    _rememberSubtitleSelection(null);
                    await controller.selectTrack(
                      TrackType.subtitle,
                      'uri:${picked.path}',
                    );
                  }
                },
                child: const Text('外挂字幕', style: TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
          _TrackOptionTile(
            key: const ValueKey<String>('osd-subtitle-off'),
            title: '关闭字幕',
            selected: _isSubtitleOff(subTracks),
            onTap: () => _selectSubtitle('no'),
          ),
          for (final t in subTracks)
            _TrackOptionTile(
              key: ValueKey<String>('osd-subtitle-track-${t.id}'),
              title: _trackLabel(t),
              selected: _isSubtitleTrackSelected(t),
              onTap: () => _selectSubtitle(t.id),
            ),
          const Divider(color: Colors.white12, height: 18),
          ..._subtitlePresentation(context, subTracks, accent),
        ],
      ),
    );
  }

  List<Widget> _subtitlePresentation(
    BuildContext context,
    List<TrackInfo> tracks,
    Color accent,
  ) {
    final selected = _controller.secondarySubtitleTrackIdNotifier.value;
    final options = {
      for (final track in tracks)
        if (track.id == selected || !_isSubtitleTrackSelected(track))
          track.id: track,
    };
    final config =
        _controller.playbackPreferencesNotifier.value.subtitlePresentation;
    final scale = _dragScale ?? config.scale;
    final position = _dragPosition ?? config.verticalPos.toDouble();
    const defaults = SubtitlePresentationConfig.defaults;
    return [
      const Text('副字幕', style: TextStyle(
        fontSize: VelaTypographyTokens.body,
        fontWeight: FontWeight.w700,
      )),
      DropdownButton<String>(
        key: const ValueKey('osd-secondary-subtitle'),
        isExpanded: true,
        value: options.containsKey(selected) ? selected : '',
        focusColor: accent.withValues(alpha: 0.16),
        dropdownColor: VelaAppearanceScope.of(context).surfaceColor,
        style: const TextStyle(
          color: Colors.white,
          fontSize: VelaTypographyTokens.label,
        ),
        items: [
          const DropdownMenuItem(value: '', child: Text('关闭')),
          for (final track in options.values)
            DropdownMenuItem(
              value: track.id,
              child: Text(_trackLabel(track), overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (value) => unawaited(
          _controller.setSecondarySubtitleTrack(value == '' ? null : value),
        ),
      ),
      Text('字幕字号 ${(scale * 100).round()}%', style: const TextStyle(
        fontSize: VelaTypographyTokens.label,
      )),
      Slider(
        key: const ValueKey('osd-subtitle-scale'),
        value: scale,
        min: SubtitlePresentationConfig.minScale,
        max: SubtitlePresentationConfig.maxScale,
        divisions: 30,
        activeColor: accent,
        label: '${(scale * 100).round()}%',
        onChanged: (value) => setState(() => _dragScale = value),
        onChangeEnd: (value) async {
          await _controller.setSubtitleScale(value);
          if (mounted && _dragScale == value) setState(() => _dragScale = null);
        },
      ),
      Text('垂直位置 ${position.round()}', style: const TextStyle(
        fontSize: VelaTypographyTokens.label,
      )),
      Slider(
        key: const ValueKey('osd-subtitle-position'),
        value: position,
        min: SubtitlePresentationConfig.minVerticalPos.toDouble(),
        max: SubtitlePresentationConfig.maxVerticalPos.toDouble(),
        divisions: 150,
        activeColor: accent,
        label: '${position.round()}',
        onChanged: (value) => setState(() => _dragPosition = value),
        onChangeEnd: (value) async {
          await _controller.setSubtitleVerticalPos(value.round());
          if (mounted && _dragPosition == value) setState(() => _dragPosition = null);
        },
      ),
      TextButton(
        style: TextButton.styleFrom(foregroundColor: accent),
        onPressed: () {
          if (_dragScale != null || _dragPosition != null) {
            setState(() {
              _dragScale = null;
              _dragPosition = null;
            });
          }
          unawaited(_controller.setSubtitleScale(defaults.scale));
          unawaited(_controller.setSubtitleVerticalPos(defaults.verticalPos));
        },
        child: const Text('复位字幕样式', style: TextStyle(
          fontSize: VelaTypographyTokens.label,
        )),
      ),
      const Divider(color: Colors.white12, height: 14),
      ..._subtitleQuickSteppers(context, scale, accent),
    ];
  }

  List<Widget> _subtitleQuickSteppers(
    BuildContext context,
    double scale,
    Color accent,
  ) {
    final subDelay = _controller.subDelaySecondsListenable.value;
    final delayText = _formatSubDelay(subDelay);
    final delayChanged = delayText != '0.0s';
    final scaleChanged =
        (scale - SubtitlePresentationConfig.defaults.scale).abs() >= 0.005;

    return <Widget>[
      const Text(
        '字幕延迟',
        style: TextStyle(
          color: Colors.white70,
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 6),
      Row(
        children: <Widget>[
          Expanded(
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-delay-minus-05'),
              label: '-0.5s',
              onTap: () => unawaited(_controller.adjustSubDelay(-0.5)),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-delay-minus-01'),
              label: '-0.1s',
              onTap: () => unawaited(_controller.adjustSubDelay(-0.1)),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-delay-reset'),
              label: delayText,
              highlighted: delayChanged,
              accent: accent,
              tooltip: '点击归零字幕延迟',
              onTap: () => unawaited(_controller.resetSubDelay()),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-delay-plus-01'),
              label: '+0.1s',
              onTap: () => unawaited(_controller.adjustSubDelay(0.1)),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-delay-plus-05'),
              label: '+0.5s',
              onTap: () => unawaited(_controller.adjustSubDelay(0.5)),
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      Row(
        children: <Widget>[
          const Text(
            '字幕大小',
            style: TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.label,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          SizedBox(
            width: 34,
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-scale-minus'),
              label: '-',
              onTap: () => unawaited(_stepSubtitleScale(-0.1)),
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 60,
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-scale-reset'),
              label: '${(scale * 100).round()}%',
              highlighted: scaleChanged,
              accent: accent,
              tooltip: '点击恢复 100%',
              onTap: () => unawaited(_resetSubtitleScale()),
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 34,
            child: _OsdQuickStepButton(
              key: const ValueKey<String>('osd-subtitle-scale-plus'),
              label: '+',
              onTap: () => unawaited(_stepSubtitleScale(0.1)),
            ),
          ),
        ],
      ),
    ];
  }

  Future<void> _stepSubtitleScale(double delta) async {
    final current = _dragScale ??
        _controller.playbackPreferencesNotifier.value.subtitlePresentation.scale;
    final clamped = (current + delta).clamp(
      SubtitlePresentationConfig.minScale,
      SubtitlePresentationConfig.maxScale,
    );
    final next = (clamped * 100).round() / 100;
    if (_dragScale != null) {
      setState(() => _dragScale = null);
    }
    await _controller.setSubtitleScale(next);
  }

  Future<void> _resetSubtitleScale() async {
    if (_dragScale != null) {
      setState(() => _dragScale = null);
    }
    await _controller.setSubtitleScale(SubtitlePresentationConfig.defaults.scale);
  }

  static String _formatSubDelay(double delay) {
    if (!delay.isFinite || delay.abs() < 0.005) return '0.0s';
    final fixed = delay.toStringAsFixed(1);
    if (fixed == '0.0' || fixed == '-0.0') return '0.0s';
    return delay > 0 ? '+${fixed}s' : '${fixed}s';
  }

  static String _trackLabel(TrackInfo t) {
    final parts = <String>[
      if (t.title != null && t.title!.isNotEmpty) t.title!,
      if (t.language != null && t.language!.isNotEmpty) t.language!,
      if (t.codec != null && t.codec!.isNotEmpty) t.codec!,
    ];
    if (parts.isEmpty) return 'Track ${t.id}';
    return parts.join(' · ');
  }
}

class _SpeedPopover extends StatelessWidget {
  const _SpeedPopover({
    required this.controller,
    this.onOpenSettings,
  });

  final VelaPlayerController controller;

  /// Opens the settings drawer so the user can unlock speed with enhancement.
  final VoidCallback? onOpenSettings;

  static const List<double> _speeds = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
  ];

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      controller,
      controller.enhancementCoordinator.activeSlotNotifier,
    ]),
    builder: (context, _) => _buildMenu(context),
  );

  Widget _buildMenu(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    final state = controller.playbackState;
    final speedLocked = controller.speedLocked;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Text(
            '倍速',
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final speed in _speeds)
                ChoiceChip(
                  label: speedLocked && speed > 1.0
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text('${speed}x'),
                            const SizedBox(width: 3),
                            const Icon(
                              Icons.lock_rounded,
                              size: 11,
                              color: Colors.white38,
                            ),
                          ],
                        )
                      : Text('${speed}x'),
                  selected: (state.rate - speed).abs() < 0.02,
                  selectedColor: accent,
                  onSelected: (_) {
                    if (speedLocked && speed > 1.0) {
                      // Locked speeds route to the settings drawer instead of
                      // silently clamping behind the user's back.
                      onOpenSettings?.call();
                      return;
                    }
                    unawaited(controller.setRate(speed));
                  },
                ),
            ],
          ),
          if (speedLocked) ...<Widget>[
            const SizedBox(height: 6),
            Row(
              children: <Widget>[
                const Icon(Icons.lock_rounded, size: 12, color: Colors.white38),
                const SizedBox(width: 4),
                const Expanded(
                  child: Text(
                    '增强模式下倍速锁定 1.0x',
                    style: TextStyle(color: Colors.white38, fontSize: 10.5),
                  ),
                ),
                if (onOpenSettings != null)
                  TextButton(
                    onPressed: onOpenSettings,
                    child: const Text('去设置', style: TextStyle(fontSize: 10.5)),
                  ),
              ],
            ),
          ],
          const Divider(color: Colors.white12, height: 18),
          const Text(
            '观影辅助 · 睡眠定时',
            style: TextStyle(
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          ValueListenableBuilder(
            valueListenable: controller.sleepTimerNotifier,
            builder: (context, action, _) => Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final option in SleepTimerAction.values)
                  ChoiceChip(
                    key: ValueKey('osd-sleep-${option.storageKey}'),
                    label: Text(option.displayLabel),
                    selected: action == option,
                    selectedColor: accent.withValues(alpha: 0.24),
                    checkmarkColor: accent,
                    onSelected: (_) =>
                        unawaited(controller.setSleepTimerAction(option)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _OsdQuickStepButton extends StatelessWidget {
  const _OsdQuickStepButton({
    super.key,
    required this.label,
    required this.onTap,
    this.highlighted = false,
    this.accent,
    this.tooltip,
  });

  final String label;
  final VoidCallback onTap;
  final bool highlighted;
  final Color? accent;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final activeAccent = accent ?? VelaAppearanceScope.of(context).accentColor;
    final button = Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        onTap: onTap,
        child: Container(
          height: 28,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: highlighted
                ? activeAccent.withValues(alpha: 0.22)
                : const Color(0x14FFFFFF),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: highlighted
                  ? activeAccent.withValues(alpha: 0.72)
                  : const Color(0x22FFFFFF),
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: highlighted ? Colors.white : Colors.white70,
              fontSize: 11,
              fontWeight: highlighted ? FontWeight.w700 : FontWeight.w500,
              fontFeatures: const <ui.FontFeature>[
                ui.FontFeature.tabularFigures(),
              ],
            ),
          ),
        ),
      ),
    );
    final hint = tooltip;
    if (hint == null || hint.isEmpty) return button;
    return Tooltip(message: hint, child: button);
  }
}

class _TrackOptionTile extends StatelessWidget {
  const _TrackOptionTile({
    super.key,
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          children: <Widget>[
            Icon(
              selected ? Icons.check_circle_rounded : Icons.circle_outlined,
              size: 14,
              color: selected ? VelaAppearanceScope.of(context).accentColor : Colors.white38,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? Colors.white : Colors.white70,
                  fontSize: VelaTypographyTokens.label,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
