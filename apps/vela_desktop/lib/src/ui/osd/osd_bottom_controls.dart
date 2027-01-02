part of '../playback_osd_overlay.dart';

class _OsdBottomControls extends StatelessWidget {
  const _OsdBottomControls({
    required this.controller,
    required this.showControls,
    required this.danmakuFocusNode,
    required this.danmakuInput,
    required this.openPopover,
    required this.anchorKeys,
    required this.onTogglePopover,
    required this.onVolumeHover,
    required this.onScrubbingChanged,
    required this.onSubmitDanmaku,
    required this.onUserInteraction,
    required this.thumbnailService,
    required this.onOpenEpisodeQueue,
    required this.queueDrawerOpen,
    required this.onOpenSettings,
    required this.settingsDrawerOpen,
  });

  final VelaPlayerController controller;
  final bool showControls;
  final FocusNode danmakuFocusNode;
  final TextEditingController danmakuInput;
  final _OsdPopover openPopover;
  final Map<_OsdPopover, GlobalKey> anchorKeys;
  final ValueChanged<_OsdPopover> onTogglePopover;
  final ValueChanged<bool> onVolumeHover;
  final ValueChanged<bool> onScrubbingChanged;
  final VoidCallback onSubmitDanmaku;
  final VoidCallback onUserInteraction;
  final ThumbnailPreviewService? thumbnailService;
  final VoidCallback? onOpenEpisodeQueue;
  final bool queueDrawerOpen;
  final VoidCallback? onOpenSettings;
  final bool settingsDrawerOpen;

  @override
  Widget build(BuildContext context) => VelaDarkroomOverride(
    active: true,
    child: ExcludeFocus(excluding: !showControls, child: Builder(builder: _buildControls)),
  );

  Widget _buildControls(BuildContext context) {
    final ctrl = controller;
    final state = ctrl.playbackState;
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[Color(0x00000000), Color(0x26000000), Color(0x4A000000)],
          stops: <double>[0.0, 0.55, 1.0],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
      child: IconTheme.merge(
        data: const IconThemeData(shadows: <Shadow>[Shadow(color: Color(0xCC000000), blurRadius: 4, offset: Offset(0, 1))]),
        child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListenableBuilder(
            listenable: Listenable.merge([
              ctrl.playbackPositionListenable,
              ctrl.playbackPreferencesNotifier,
              ctrl.burstPeaksNotifier,
            ]),
            builder: (context, _) {
              final posState = ctrl.playbackPositionListenable.value;
              return _HeatmapSeekBar(
                position: posState.position,
                duration: posState.duration,
                chaptersListenable: ctrl.chaptersListenable,
                buffered: posState.buffered,
                buckets: ctrl.densityBuckets,
                burstPeaks: ctrl.burstPeaksNotifier.value,
                thumbnailService: thumbnailService,
                previewEnabled: ctrl.playbackPreferencesNotifier
                    .value.seekThumbnailPreviewEnabled,
                mediaKey: ctrl.currentItem?.locator,
                osdVisible: showControls,
                onScrubbingChanged: onScrubbingChanged,
                onSeek: (target) {
                  onUserInteraction();
                  unawaited(ctrl.seekTo(target));
                },
              );
            },
          ),
          const SizedBox(height: 2),
          LayoutBuilder(
            builder: (context, constraints) {
              final maxWidth = constraints.maxWidth;
              final compact = maxWidth < 720;
              final timeReadout = ValueListenableBuilder<PlaybackState>(
                valueListenable: ctrl.playbackPositionListenable,
                builder: (context, posState, _) {
                  return Text(
                    '${_formatOsdTime(posState.position)} / ${_formatOsdTime(posState.duration)}',
                    style: TextStyle(
                      color: tokens.textPrimaryColor,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const <ui.FontFeature>[
                        ui.FontFeature.tabularFigures(),
                      ],
                      shadows: const <Shadow>[Shadow(color: Color(0xCC000000), blurRadius: 4, offset: Offset(0, 1))],
                    ),
                  );
                },
              );
              if (ctrl.windowState.isPip) {
                return Row(
                  children: <Widget>[
                    _OsdIconButton(
                      tooltip: state.isPlaying
                          ? '暂停 (Space)'
                          : '播放 (Space)',
                      icon: state.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      iconSize: 30,
                      onTap: () {
                        onUserInteraction();
                        unawaited(ctrl.togglePlayPause());
                      },
                    ),
                    const Spacer(),
                    timeReadout,
                  ],
                );
              }

              final leftCluster = <Widget>[
                if (ctrl.hasPreviousLocalEpisode) ...<Widget>[
                  _skipEpisodeButton(tokens, previous: true),
                  const SizedBox(width: 2),
                ],
                _OsdIconButton(
                  tooltip:
                      state.isPlaying ? '暂停 (Space)' : '播放 (Space)',
                  icon: state.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  iconSize: 30,
                  onTap: () {
                    onUserInteraction();
                    unawaited(ctrl.togglePlayPause());
                  },
                ),
                _skipEpisodeButton(tokens, previous: false),
                const SizedBox(width: 6),
                timeReadout,
              ];

              final danmakuToggleButton = _OsdGlassIconButton(
                key: const ValueKey<String>('osd-danmaku-toggle'),
                tooltip: ctrl.danmakuVisible
                    ? '关闭弹幕 (D)'
                    : '显示弹幕 (D)',
                icon: ctrl.danmakuVisible
                    ? Icons.subtitles_rounded
                    : Icons.subtitles_off_rounded,
                active: ctrl.danmakuVisible,
                onTap: () {
                  onUserInteraction();
                  ctrl.toggleDanmakuVisible();
                },
              );
              final danmakuSettingsButton = KeyedSubtree(
                key: anchorKeys[_OsdPopover.danmaku],
                child: _OsdGlassIconButton(
                  key: const ValueKey<String>('osd-danmaku-settings'),
                  tooltip: '弹幕设置',
                  icon: Icons.tune_rounded,
                  active: openPopover == _OsdPopover.danmaku,
                  onTap: () => onTogglePopover(_OsdPopover.danmaku),
                ),
              );

              final rightCluster = <Widget>[
                if (!compact) ...<Widget>[
                  KeyedSubtree(
                    key: anchorKeys[_OsdPopover.quality],
                    child: ListenableBuilder(
                      listenable: Listenable.merge([
                        ctrl.enhancementStatus,
                        ctrl.enhancementCoordinator.activeSlotNotifier,
                        ctrl.enhancementCoordinator.qualitySlotsNotifier,
                        ctrl.enhancementCoordinator.filterFailedNotifier,
                      ]),
                      builder: (context, _) {
                        final status = ctrl.enhancementStatus.value;
                        final statusWarning = _hasEnhancementStatusWarning(status);
                        final filterFailed = ctrl.enhancementCoordinator.filterFailedNotifier.value;
                        final hasFallbackWarning = statusWarning || filterFailed;
                        final badgeColor = enhancementActivationColor(
                          filterFailed && !statusWarning
                              ? EnhancementActivation.blocked
                              : status.activation,
                        );
                        return Stack(
                          clipBehavior: Clip.none,
                          children: <Widget>[
                            _OsdPillButton(
                              key: const ValueKey<String>('osd-quality-pill'),
                              label: qualitySlotPrimaryLabel(
                                ctrl.activeSlotSpec,
                              ),
                              active: openPopover == _OsdPopover.quality || ctrl.activeSlot > 0,
                              accent: accent,
                              tooltip: '画质增强',
                              leadingIcon: Icons.settings_rounded,
                              rotateIconOnHoverDegrees: -45.0,
                              onTap: () => onTogglePopover(
                                _OsdPopover.quality,
                              ),
                            ),
                            if (hasFallbackWarning)
                              Positioned(
                                top: 3,
                                right: 3,
                                child: IgnorePointer(
                                  child: Container(
                                    key: const ValueKey<String>('osd-quality-fallback-dot'),
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      color: badgeColor,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: const Color(0xFF151821),
                                        width: 1,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 7),
                  KeyedSubtree(
                    key: anchorKeys[_OsdPopover.tracks],
                    child: _OsdPillButton(
                      key: const ValueKey<String>('osd-subtitle-pill'),
                      label: '字幕',
                      active: openPopover == _OsdPopover.tracks,
                      accent: accent,
                      tooltip: '音轨与字幕',
                      onTap: () => onTogglePopover(_OsdPopover.tracks),
                    ),
                  ),
                  const SizedBox(width: 7),
                  KeyedSubtree(
                    key: anchorKeys[_OsdPopover.speed],
                    child: _OsdPillButton(
                      key: const ValueKey<String>('osd-speed-pill'),
                      label:
                          '${state.rate.toStringAsFixed(state.rate == state.rate.roundToDouble() ? 1 : 2)}x',
                      active: openPopover == _OsdPopover.speed,
                      accent: accent,
                      onTap: () => onTogglePopover(_OsdPopover.speed),
                    ),
                  ),
                  const SizedBox(width: 7),
                ],
                KeyedSubtree(
                  key: anchorKeys[_OsdPopover.aspect],
                  child: _OsdIconButton(
                    tooltip: '画面比例',
                    icon: Icons.aspect_ratio_rounded,
                    active: openPopover == _OsdPopover.aspect,
                    onTap: () => onTogglePopover(_OsdPopover.aspect),
                  ),
                ),
                const SizedBox(width: 6),
                KeyedSubtree(
                  key: anchorKeys[_OsdPopover.volume],
                  child: _VolumeControl(
                    controller: ctrl,
                    onInteraction: onUserInteraction,
                    onHoverChanged: onVolumeHover,
                  ),
                ),
                const SizedBox(width: 4),
                if (!compact)
                  KeyedSubtree(
                    key: const ValueKey<String>('osd-settings'),
                    child: _OsdIconButton(
                      tooltip: '播放设置',
                      enabled: onOpenSettings != null,
                      icon: Icons.settings_rounded,
                      rotateOnHoverDegrees: -45.0,
                      active: settingsDrawerOpen,
                      onTap: () {
                        onUserInteraction();
                        onOpenSettings?.call();
                      },
                    ),
                  ),
                if (!compact && onOpenEpisodeQueue != null)
                  KeyedSubtree(
                    key: const ValueKey<String>('osd-episode-queue'),
                    child: _OsdIconButton(
                      tooltip: '选集',
                      icon: Icons.playlist_play_rounded,
                      active: queueDrawerOpen,
                      onTap: () {
                        onUserInteraction();
                        onOpenEpisodeQueue!();
                      },
                    ),
                  ),
                KeyedSubtree(
                  key: const ValueKey<String>('osd-fullscreen'),
                  child: _OsdIconButton(
                    active: ctrl.windowState.isFullscreen,
                    tooltip: ctrl.windowState.isFullscreen
                        ? '退出全屏 (F11)'
                        : '全屏 (F11)',
                    icon: ctrl.windowState.isFullscreen
                        ? Icons.fullscreen_exit_rounded
                        : Icons.fullscreen_rounded,
                    onTap: () {
                      onUserInteraction();
                      unawaited(ctrl.toggleFullscreen());
                    },
                  ),
                ),
              ];

              final capsuleWidget = KeyedSubtree(
                key: anchorKeys[_OsdPopover.sendStyle],
                child: _DanmakuSendCapsule(
                  focusNode: danmakuFocusNode,
                  textController: danmakuInput,
                  styleActive:
                      openPopover == _OsdPopover.sendStyle,
                  onOpenStyle: () =>
                      onTogglePopover(_OsdPopover.sendStyle),
                  onSubmit: onSubmitDanmaku,
                ),
              );

              const double danmakuLeftControlsWidth = 80.0;
              final estimatedLeftWidth =
                  (ctrl.hasPreviousLocalEpisode ? 38.0 : 0.0) +
                  42.0 +
                  36.0 +
                  6.0 +
                  (state.duration.inHours > 0 ? 132.0 : 96.0) +
                  12.0;
              final estimatedRightWidth =
                  104.0 +
                  7.0 +
                  56.0 +
                  7.0 +
                  58.0 +
                  7.0 +
                  40.0 +
                  4.0 +
                  36.0 +
                  36.0 +
                  (onOpenEpisodeQueue != null ? 36.0 : 0.0) +
                  36.0 +
                  16.0;
              final halfWidth = maxWidth / 2;
              final maxCenteredHalf = math.min(
                halfWidth -
                    estimatedLeftWidth -
                    danmakuLeftControlsWidth,
                halfWidth - estimatedRightWidth,
              );
              final canCenterCapsule =
                  !compact && maxCenteredHalf >= 125.0;

              if (canCenterCapsule) {
                final centeredWidth =
                    (maxCenteredHalf * 2).clamp(250.0, 300.0);
                final groupLeft =
                    (maxWidth - centeredWidth) / 2 -
                    danmakuLeftControlsWidth;
                return Stack(
                  alignment: Alignment.center,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        ...leftCluster,
                        const Spacer(),
                        ...rightCluster,
                      ],
                    ),
                    Positioned(
                      left: groupLeft,
                      top: 0,
                      bottom: 0,
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            SizedBox(
                              width: danmakuLeftControlsWidth,
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.end,
                                children: <Widget>[
                                  danmakuToggleButton,
                                  const SizedBox(width: 4),
                                  danmakuSettingsButton,
                                  const SizedBox(width: 8),
                                ],
                              ),
                            ),
                            SizedBox(
                              key: const ValueKey<String>('osd-danmaku-capsule-centered'),
                              width: centeredWidth,
                              child: capsuleWidget,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              }

              // Keep the full set of controls at intermediate
              // widths where the send capsule needs its own row.
              if ((!compact && maxWidth < 935) ||
                  (maxWidth >= 460 && maxWidth < 510)) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        danmakuToggleButton,
                        if (!compact) ...[const SizedBox(width: 4), danmakuSettingsButton],
                        const SizedBox(width: 8),
                        Flexible(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 300),
                            child: capsuleWidget,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(children: [
                      ...leftCluster,
                      const Spacer(),
                      ...rightCluster,
                    ]),
                  ],
                );
              }

              return Row(
                children: <Widget>[
                  ...leftCluster,
                  const SizedBox(width: 8),
                  if (maxWidth >= 460) ...<Widget>[
                    danmakuToggleButton,
                    if (!compact) ...[const SizedBox(width: 4), danmakuSettingsButton],
                    const SizedBox(width: 6),
                    Expanded(
                      child: Align(
                        alignment: Alignment.center,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxWidth: 300,
                          ),
                          child: capsuleWidget,
                        ),
                      ),
                    ),
                  ] else ...<Widget>[
                    const Spacer(),
                    danmakuToggleButton,
                  ],
                  const SizedBox(width: 8),
                  ...rightCluster,
                ],
              );
            },
          ),
        ],
      ),
      ),
    );
  }

  Widget _skipEpisodeButton(VelaVisualTokens tokens, {required bool previous}) {
    final ctrl = controller;
    final enabled =
        previous ? ctrl.hasPreviousLocalEpisode : ctrl.hasNextLocalEpisode;
    final title =
        previous ? ctrl.previousLocalEpisodeTitle : ctrl.nextLocalEpisodeTitle;
    final label = previous ? '上一个' : '下一个';
    return VelaInteractiveIconButton(
      tooltip: title == null ? label : '$label（$title）',
      icon: previous ? Icons.skip_previous_rounded : Icons.skip_next_rounded,
      iconSize: 24,
      color: enabled ? tokens.iconPrimaryColor : tokens.iconMutedColor,
      enabled: enabled,
      onTap: () {
        onUserInteraction();
        unawaited(
          previous
              ? ctrl.playPreviousLocalEpisode()
              : ctrl.playNextLocalEpisode(),
        );
      },
    );
  }
}
