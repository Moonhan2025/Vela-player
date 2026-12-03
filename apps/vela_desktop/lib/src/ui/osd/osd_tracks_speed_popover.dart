part of '../playback_osd_overlay.dart';

class _TracksAndSpeedPopover extends StatefulWidget {
  const _TracksAndSpeedPopover({
    required this.controller,
    this.onOpenSettings,
  });

  final VelaPlayerController controller;

  /// Opens the settings drawer so the user can unlock speed with enhancement.
  final VoidCallback? onOpenSettings;

  @override
  State<_TracksAndSpeedPopover> createState() => _TracksAndSpeedPopoverState();
}

class _TracksAndSpeedPopoverState extends State<_TracksAndSpeedPopover> {
  static const List<double> _speeds = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
  ];

  /// mpv's live `sid`, read once when the menu opens (M4.2 read-only API).
  ///
  /// mpv auto-selects a subtitle track at load, but the frozen `TrackInfo`
  /// snapshot can still carry `isSelected: false` for every track, so the menu
  /// used to open with no check mark at all. `sid` is the authoritative source;
  /// [null] means "not resolved yet / 'auto'" and the UI falls back to the
  /// [TrackInfo.isSelected] snapshot.
  String? _engineSid;
  bool _sidResolved = false;

  VelaPlayerController get _controller => widget.controller;

  VoidCallback? get _onOpenSettings => widget.onOpenSettings;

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
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: _controller.enhancementCoordinator.activeSlotNotifier,
    builder: (context, _, _) => _buildMenu(),
  );

  Widget _buildMenu() {
    final controller = _controller;
    final state = controller.playbackState;
    final speedLocked = controller.speedLocked;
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
                  selectedColor: const Color(0xFF00AEEC),
                  onSelected: (_) {
                    if (speedLocked && speed > 1.0) {
                      // Locked speeds route to the settings drawer instead of
                      // silently clamping behind the user's back.
                      _onOpenSettings?.call();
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
                if (_onOpenSettings != null)
                  TextButton(
                    onPressed: _onOpenSettings,
                    child: const Text('去设置', style: TextStyle(fontSize: 10.5)),
                  ),
              ],
            ),
          ],
          const Divider(color: Colors.white12, height: 18),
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
        ],
      ),
    );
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
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          children: <Widget>[
            Icon(
              selected ? Icons.check_circle_rounded : Icons.circle_outlined,
              size: 14,
              color: selected ? const Color(0xFF00AEEC) : Colors.white38,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? Colors.white : Colors.white70,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
