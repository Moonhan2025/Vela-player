// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../app/app_version.dart';
import '../../startup/issue_feedback_helper.dart';
import '../appearance_tokens_ext.dart';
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
    this.onReportIssue,
  });

  final VoidCallback onCheckUpdates;
  final VoidCallback onShowChangelog;
  final VoidCallback onOpenUpdateSettings;
  final VoidCallback onOpenDiagnostics;
  final Future<void> Function()? onReportIssue;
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
          ControlCenterActionButton(
            buttonKey: const ValueKey('about-check-updates'),
            variant: ControlCenterActionVariant.primary,
            icon: Icons.refresh_rounded,
            label: '检查更新',
            onPressed: onCheckUpdates,
          ),
          ControlCenterActionButton(
            variant: ControlCenterActionVariant.secondary,
            label: '更新日志',
            onPressed: onShowChangelog,
          ),
          ControlCenterActionButton(
            buttonKey: const ValueKey('about-report-issue'),
            variant: ControlCenterActionVariant.secondary,
            label: '反馈问题',
            onPressed: () async {
              final report = onReportIssue;
              if (report != null) {
                await report();
              } else {
                onOpenLink(IssueFeedbackHelper.buildGitHubIssueUri(
                  appVersion: kAppVersion,
                  environmentSummary: '',
                ));
              }
            },
          ),
        ],
      ),
      const SizedBox(height: 20),
      LayoutBuilder(
        builder: (context, constraints) {
          const gap = 12.0;
          final sideBySide = constraints.maxWidth >= 600;
          final projectCard = _AboutCard(
            title: '项目',
            expandCard: sideBySide,
            children: [
              _link('源代码', '$_project/tree/v$kAppVersion'),
              _link('项目主页', _project),
              _link('问题反馈', '$_project/issues'),
              _AboutAction(label: '更新设置', onPressed: onOpenUpdateSettings),
            ],
          );
          final supportCard = _AboutCard(
            title: '开源与支持',
            expandCard: sideBySide,
            children: [
              _link('MIT 许可证', '$_releaseDocs/LICENSE'),
              _link('第三方许可', '$_releaseDocs/THIRD_PARTY_LICENSES.md'),
              _link('致谢', '$_releaseDocs/README.md'),
              _AboutAction(label: '运行诊断摘要', onPressed: onOpenDiagnostics),
            ],
          );
          if (sideBySide) {
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: projectCard),
                  const SizedBox(width: gap),
                  Expanded(child: supportCard),
                ],
              ),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              projectCard,
              const SizedBox(height: gap),
              supportCard,
            ],
          );
        },
      ),
    ],
  );
}

class _AboutCard extends StatelessWidget {
  const _AboutCard({
    required this.title,
    required this.children,
    required this.expandCard,
  });

  final String title;
  final List<Widget> children;
  final bool expandCard;

  @override
  Widget build(BuildContext context) {
    final card = ControlCenterGroupedCard(children: children);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ControlCenterSectionTitle(title: title),
        if (expandCard) Expanded(child: card) else card,
      ],
    );
  }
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
    style: TextButton.styleFrom(
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
    ),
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
