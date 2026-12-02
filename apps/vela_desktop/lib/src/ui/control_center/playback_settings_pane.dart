import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../app/vela_player_controller.dart';
import '../slot_labels.dart';
import 'control_center_widgets.dart';

/// Shell-less playback & subtitle settings pane.
///
/// Reads the existing controller getters and calls the existing setters only;
/// no new controller API is introduced. The whole body is wrapped in a
/// [ListenableBuilder] on the controller so it reflects auto-next / speed-lock
/// changes, but it is a standalone widget outside the Plan B stage cutout and
/// outside the danmaku painter.
class PlaybackSettingsPane extends StatelessWidget {
  const PlaybackSettingsPane({super.key, required this.controller});

  final VelaPlayerController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final slot = controller.activeSlotSpec;
        return ControlCenterPanelBody(
          key: const ValueKey<String>('control-center-playback-pane'),
          children: <Widget>[
            const ControlCenterPaneHeader(
              icon: Icons.play_circle_outline_rounded,
              title: '播放与字幕',
              subtitle: '自动连播、增强时的倍速策略与当前活动槽位；字幕/音轨切换仍在播放 OSD 内完成。',
              iconColor: kControlCenterBlue,
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '播放行为'),
            ControlCenterSwitchRow(
              label: '自动连播下一集',
              description: '片尾无提示直接切换，默认开启。',
              value: controller.autoNextEnabled,
              switchKey: const ValueKey<String>('playback-auto-next-switch'),
              onChanged: (value) =>
                  unawaited(controller.setAutoNextEnabled(value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '允许增强时倍速',
              description: '超分/补帧激活时仍可调倍速，默认锁定 1.0x 防掉帧。',
              value: controller.allowSpeedWithEnhancement,
              switchKey: const ValueKey<String>('playback-allow-speed-switch'),
              onChanged: (value) => unawaited(
                controller.setAllowSpeedWithEnhancement(value),
              ),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '当前活动槽位'),
            ControlCenterCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ControlCenterKeyValue(
                    label: '槽位',
                    value: qualitySlotPrimaryLabel(slot),
                    highlight: true,
                  ),
                  ControlCenterKeyValue(
                    label: '画质方案',
                    // Never surface the developer tier enum
                    // (`passthrough` / `flagship` / …): plain Chinese only.
                    value: qualitySlotModelSubtitle(slot) ?? '原画直通',
                  ),
                  ControlCenterKeyValue(
                    label: '超分 / 补帧',
                    value: '${slot.usesUpscale ? '超分' : '未超分'} · '
                        '${slot.usesRife ? 'RIFE' : '未补帧'}',
                  ),
                  ControlCenterKeyValue(
                    label: '倍速锁',
                    value: controller.speedLocked ? '锁定 1.0x' : '未锁定',
                    highlight: controller.speedLocked,
                  ),
                  if (controller.speedLocked)
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                        '增强槽位激活时默认锁定 1.0x；如确需倍速，请打开上方「允许增强时倍速」。',
                        style: TextStyle(
                          color: Colors.white38,
                          fontSize: 10.5,
                          height: 1.45,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            ControlCenterCard(
              color: const Color(0xFF101822),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Icon(
                    Icons.subtitles_outlined,
                    size: 16,
                    color: kControlCenterBlue,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '字幕 / 音轨切换：请在播放 OSD 中操作（底部控制栏 → 字幕 / 音轨）。'
                      '本页不重复实现轨道列表，避免与播放链路产生第二套状态。',
                      style: TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}