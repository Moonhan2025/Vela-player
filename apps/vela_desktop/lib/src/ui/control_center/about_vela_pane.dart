// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../app/app_version.dart';
import '../vela_brand_mark.dart';
import 'control_center_widgets.dart';

const _project = 'https://github.com/Moonhan2025/Vela-player';
const _releaseDocs = '$_project/blob/v$kAppVersion';

/// Shell-less project information and support links.
class AboutVelaPane extends StatelessWidget {
  const AboutVelaPane({
    super.key,
    required this.onCheckUpdates,
    required this.onShowChangelog,
    required this.onOpenUpdateSettings,
    required this.onOpenDiagnostics,
    required this.onOpenLink,
  });

  final VoidCallback onCheckUpdates;
  final VoidCallback onShowChangelog;
  final VoidCallback onOpenUpdateSettings;
  final VoidCallback onOpenDiagnostics;
  final ValueChanged<Uri> onOpenLink;

  Widget _link(String label, String url) => _AboutAction(
    label: label,
    external: true,
    onPressed: () => onOpenLink(Uri.parse(url)),
  );

  @override
  Widget build(BuildContext context) => ControlCenterPanelBody(
    key: const ValueKey('control-center-about-pane'),
    children: [
      Row(
        children: [
          const VelaBrandMark(size: 54, showAmbientGlow: true),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Vela', style: Theme.of(context).textTheme.headlineSmall),
                const Text('版本 $kAppVersion'),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      const Text('片源无关 × 弹幕永存 × 画质越级'),
      const SizedBox(height: 16),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          FilledButton.icon(
            key: const ValueKey('about-check-updates'),
            onPressed: onCheckUpdates,
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('检查更新'),
          ),
          OutlinedButton(
            onPressed: onShowChangelog,
            child: const Text('更新日志'),
          ),
        ],
      ),
      const SizedBox(height: 20),
      LayoutBuilder(
        builder: (context, constraints) {
          const gap = 12.0;
          final width = constraints.maxWidth >= 600
              ? (constraints.maxWidth - gap) / 2
              : constraints.maxWidth;
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              SizedBox(
                width: width,
                child: _AboutCard(
                  title: '项目',
                  children: [
                    _link('源代码', '$_project/tree/v$kAppVersion'),
                    _link('项目主页', _project),
                    _link('问题反馈', '$_project/issues'),
                    _AboutAction(label: '更新设置', onPressed: onOpenUpdateSettings),
                  ],
                ),
              ),
              SizedBox(
                width: width,
                child: _AboutCard(
                  title: '开源与支持',
                  children: [
                    _link('MIT 许可证', '$_releaseDocs/LICENSE'),
                    _link('第三方许可', '$_releaseDocs/THIRD_PARTY_LICENSES.md'),
                    const Padding(
                      padding: EdgeInsets.fromLTRB(12, 2, 12, 8),
                      child: Text(
                        'danmu_api 以 AGPL-3.0 授权，通过本机 HTTP 作为独立侧车运行。'
                        '增强组件清单中的 TensorRT Runtime 与 RIFE 许可仍待核实。',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.fromLTRB(12, 4, 12, 8),
                      child: Text(
                        '感谢 mpv、FFmpeg、Flutter、AnimeJaNai 社区及参与测试和反馈的贡献者。',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                    ),
                    _link('致谢', '$_releaseDocs/README.md'),
                    _AboutAction(label: '运行诊断摘要', onPressed: onOpenDiagnostics),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    ],
  );
}

class _AboutCard extends StatelessWidget {
  const _AboutCard({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => ControlCenterCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [ControlCenterSectionTitle(title: title), ...children],
    ),
  );
}

class _AboutAction extends StatelessWidget {
  const _AboutAction({
    required this.label,
    required this.onPressed,
    this.external = false,
  });

  final String label;
  final VoidCallback onPressed;
  final bool external;

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(alignment: Alignment.centerLeft),
    child: Row(
      children: [
        Expanded(child: Text(label)),
        Icon(
          external ? Icons.open_in_new_rounded : Icons.chevron_right_rounded,
          size: 16,
        ),
      ],
    ),
  );
}
