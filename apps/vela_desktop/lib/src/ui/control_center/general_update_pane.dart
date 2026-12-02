import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_version.dart';
import '../../app/release_update_check.dart';
import 'control_center_widgets.dart';

/// Shell-less "general & updates" pane.
///
/// Read-only update check: reuses [ReleaseUpdateChecker] (one unauthenticated
/// GitHub request), never downloads, never installs and never opens a second
/// window. Network failures stay silent and degrade to an offline message.
class GeneralUpdatePane extends StatefulWidget {
  const GeneralUpdatePane({
    super.key,
    this.checker,
    this.currentVersion = kAppVersion,
    this.channel = kAppReleaseChannel,
  });

  /// Injectable checker for widget tests; production builds default to a
  /// freshly owned [ReleaseUpdateChecker].
  final ReleaseUpdateChecker? checker;
  final String currentVersion;
  final String channel;

  @override
  State<GeneralUpdatePane> createState() => _GeneralUpdatePaneState();
}

class _GeneralUpdatePaneState extends State<GeneralUpdatePane> {
  ReleaseUpdateChecker? _ownedChecker;
  bool _busy = false;
  bool _checked = false;
  VelaReleaseInfo? _release;
  String? _error;

  ReleaseUpdateChecker get _checker =>
      widget.checker ??
      (_ownedChecker ??= ReleaseUpdateChecker(
        currentVersion: widget.currentVersion,
      ));

  @override
  void dispose() {
    _ownedChecker?.close();
    super.dispose();
  }

  Future<void> _check() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    VelaReleaseInfo? release;
    String? error;
    try {
      release = await _checker.checkForUpdate();
    } catch (e) {
      // The production checker already swallows transport errors; this guards
      // an injected checker from taking the pane down.
      error = '检查更新失败（离线或网络受限）：$e';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _checked = true;
      _release = release;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final release = _release;
    return ControlCenterPanelBody(
      key: const ValueKey<String>('control-center-general-pane'),
      children: <Widget>[
        const ControlCenterPaneHeader(
          icon: Icons.system_update_alt_rounded,
          title: '常规与更新',
          subtitle: '版本信息、发布渠道与只读更新检查；不会自动下载或安装。',
          iconColor: kControlCenterBlue,
        ),
        const SizedBox(height: 14),
        const ControlCenterSectionTitle(title: '版本'),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ControlCenterKeyValue(
                label: '当前版本',
                value: widget.currentVersion,
                highlight: true,
                monospace: true,
              ),
              ControlCenterKeyValue(
                label: '发布渠道',
                value: widget.channel,
                monospace: true,
              ),
              const SizedBox(height: 4),
              const Text(
                '检查更新只做一次 GitHub Releases 只读查询；发现新版本后仅展示发布页链接，'
                '由你自行决定是否前往下载。',
                style: TextStyle(
                  color: Colors.white54,
                  fontSize: 11,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.icon(
                    key: const ValueKey<String>('general-check-update'),
                    style: FilledButton.styleFrom(
                      backgroundColor: kControlCenterBlue,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: _busy ? null : () => unawaited(_check()),
                    icon: _busy
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.refresh_rounded, size: 16),
                    label: Text(_busy ? '正在检查…' : '检查更新'),
                  ),
                  if (_checked)
                    TextButton(
                      key: const ValueKey<String>('general-check-again'),
                      onPressed: _busy ? null : () => unawaited(_check()),
                      child: const Text('重新检查'),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (_error != null)
          ControlCenterCard(
            color: const Color(0xFF221417),
            borderColor: kControlCenterDanger.withValues(alpha: 0.5),
            child: Text(
              _error!,
              key: const ValueKey<String>('general-update-error'),
              style: const TextStyle(
                color: kControlCenterDanger,
                fontSize: 11.5,
                height: 1.45,
              ),
            ),
          )
        else if (_checked && release == null)
          const ControlCenterCard(
            child: Text(
              '未检查到更新，或当前处于离线状态。',
              key: ValueKey<String>('general-update-none'),
              style: TextStyle(
                color: Colors.white54,
                fontSize: 11.5,
                height: 1.45,
              ),
            ),
          )
        else if (release != null)
          ControlCenterCard(
            color: const Color(0xFF10221C),
            borderColor: const Color(0xFF00C9A7).withValues(alpha: 0.5),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '发现新版本 ${release.version}（${release.tagName}）',
                  key: const ValueKey<String>('general-update-available'),
                  style: const TextStyle(
                    color: Color(0xFF00C9A7),
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: <Widget>[
                    const Icon(
                      Icons.link_rounded,
                      size: 13,
                      color: Colors.white38,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: SelectableText(
                        release.htmlUrl,
                        style: const TextStyle(
                          color: kControlCenterBlue,
                          fontSize: 10.5,
                          fontFamily: 'Consolas',
                          fontFamilyFallback: <String>[
                            'Microsoft YaHei UI',
                            'sans-serif',
                          ],
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey<String>('general-copy-release-link'),
                      tooltip: '复制发布页链接',
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      onPressed: () => unawaited(
                        Clipboard.setData(
                          ClipboardData(text: release.htmlUrl),
                        ),
                      ),
                      icon: const Icon(
                        Icons.content_copy_rounded,
                        size: 14,
                        color: Colors.white54,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        const SizedBox(height: 14),
        const ControlCenterSectionTitle(title: '关于'),
        const ControlCenterCard(
          child: Text(
            'Vela · 片源无关 × 弹幕永存 × 画质越级\n'
            'v0.8.0 起引入「NVIDIA AI 增强（AJI 原生加速）」控制中心基座：'
            'BYOR 自备运行时导入、软硬件预检与 S0–S3 档位；'
            '下载器与真 engine 构建留待后续里程碑。',
            style: TextStyle(
              color: Colors.white54,
              fontSize: 11,
              height: 1.6,
            ),
          ),
        ),
      ],
    );
  }
}