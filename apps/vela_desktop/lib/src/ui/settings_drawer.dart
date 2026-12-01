import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/vela_player_controller.dart';

/// Player settings drawer, intentionally separate from the diagnostics panel.
///
/// The [Focus] scope claims the keyboard while the drawer is mounted, exactly
/// like the episode queue drawer: opening it releases a focused danmaku
/// capsule / IME session, and Escape is routed by the shell's S-01 dismissal
/// ladder (popover -> drawer -> i/T stats panel -> fullscreen). The drawer
/// deliberately does not handle Escape locally, otherwise it would shadow a
/// floating OSD card opened later, which must always win the first Escape.
class SettingsDrawer extends StatelessWidget {
  const SettingsDrawer({
    super.key,
    required this.controller,
    required this.onClose,
  });

  final VelaPlayerController controller;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      child: Container(
        width: 380,
        decoration: const BoxDecoration(
          color: Color(0xFF14161D),
          border: Border(left: BorderSide(color: Color(0x22FFFFFF))),
        ),
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Icon(
                  Icons.settings_rounded,
                  size: 17,
                  color: Color(0xFFFB7299),
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '播放设置',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '收起',
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: onClose,
                  icon: const Icon(Icons.close, size: 16, color: Colors.white60),
                ),
              ],
            ),
            const Divider(color: Colors.white12, height: 16),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
              decoration: BoxDecoration(
                color: const Color(0xFF0F1117),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0x1FFFFFFF)),
              ),
              child: Row(
                children: <Widget>[
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '自动连播下一集',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        SizedBox(height: 3),
                        Text(
                          '片尾无提示直接切换，默认开启',
                          style:
                              TextStyle(color: Colors.white38, fontSize: 10.5),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: controller.autoNextEnabled,
                    activeThumbColor: const Color(0xFFFB7299),
                    activeTrackColor: const Color(0x66FB7299),
                    onChanged: (value) =>
                        unawaited(controller.setAutoNextEnabled(value)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
              decoration: BoxDecoration(
                color: const Color(0xFF0F1117),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0x1FFFFFFF)),
              ),
              child: Row(
                children: <Widget>[
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '允许增强时倍速',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        SizedBox(height: 3),
                        Text(
                          '超分/补帧激活时仍可调倍速，默认锁定 1.0x 防掉帧',
                          style:
                              TextStyle(color: Colors.white38, fontSize: 10.5),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: controller.allowSpeedWithEnhancement,
                    activeThumbColor: const Color(0xFFFB7299),
                    activeTrackColor: const Color(0x66FB7299),
                    onChanged: (value) => unawaited(
                      controller.setAllowSpeedWithEnhancement(value),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            // Diagnostics entry: same card style as the switches above, with a
            // chevron instead of a toggle. The shell already collapses settings
            // whenever diagnostics opens (mutual exclusion), so a plain toggle
            // call is enough here.
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                key: const ValueKey<String>('settings-diagnostics-entry'),
                behavior: HitTestBehavior.opaque,
                onTap: controller.toggleDiagnosticsDrawer,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F1117),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0x1FFFFFFF)),
                  ),
                  child: const Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '诊断信息',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            SizedBox(height: 3),
                            Text(
                              '实时遥测、渲染与滤镜状态',
                              style: TextStyle(
                                color: Colors.white38,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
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
            ),
          ],
        ),
      ),
    );
  }
}