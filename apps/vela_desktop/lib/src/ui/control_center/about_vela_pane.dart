import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../config/index.dart' show kAppVersion, IssueFeedbackHelper;
import '../appearance_tokens_ext.dart';
import '../vela_brand_mark.dart';
import 'control_center_widgets.dart';

const _project = 'https://github.com/Moonhan2025/Vela-player';
const _releaseDocs = '$_project/blob/v$kAppVersion';

/// Shell-less project information and support links.
class AboutVelaPane extends StatelessWidget {
  const AboutVelaPane({
    super.key,
    required this.onShowChangelog,
    required this.onOpenDiagnostics,
    required this.onOpenLink,
    this.onReportIssue,
  });

  final VoidCallback onShowChangelog;
  final VoidCallback onOpenDiagnostics;
  final Future<void> Function()? onReportIssue;
  final ValueChanged<Uri> onOpenLink;

  Widget _link(IconData icon, String label, String url) => _AboutAction(
    icon: icon,
    label: label,
    external: true,
    onPressed: () => onOpenLink(Uri.parse(url)),
  );

  @override
  Widget build(BuildContext context) => ControlCenterPanelBody(
    key: const ValueKey('control-center-about-pane'),
    children: [
      const SizedBox(height: 16),
      const Center(
        child: VelaBrandMark(size: 76, showAmbientGlow: true, floating: false),
      ),
      const SizedBox(height: 14),
      Text(
        'Vela',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.headlineMedium?.copyWith(
          color: VelaAppearanceScope.of(context).textPrimaryColor,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 4),
      const _VersionLabel(),
      const SizedBox(height: 12),
      Text(
        '片源无关 × 弹幕永存 × 画质越级',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(color: VelaAppearanceScope.of(context).textSecondaryColor),
      ),
      const SizedBox(height: 22),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(child: _AboutShortcut(
            buttonKey: const ValueKey('about-show-changelog'),
            icon: Icons.history_rounded,
            label: '更新日志',
            onPressed: () {
              if (ModalRoute.of(context)?.isCurrent != false) onShowChangelog();
              return null;
            },
          )),
          SizedBox(
            height: 16,
            child: VerticalDivider(width: 16, thickness: 1, color: VelaAppearanceScope.of(context).hairlineBorderColor),
          ),
          Flexible(child: _AboutShortcut(
            buttonKey: const ValueKey('about-report-issue'),
            icon: Icons.feedback_outlined,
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
          )),
        ],
      ),
      const SizedBox(height: 32),
      LayoutBuilder(
        builder: (context, constraints) {
          const gap = 20.0;
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          final sideBySide = constraints.maxWidth >= 600 &&
              constraints.maxWidth >= 480 * scale;
          final projectCard = _AboutCard(
            title: '项目',
            expandCard: sideBySide,
            children: [
              _link(Icons.menu_book_rounded, '使用指南', '$_project#下载与上手'),
              _link(Icons.home_outlined, '项目主页', _project),
              _link(Icons.code_rounded, '源代码', '$_project/tree/v$kAppVersion'),
              _link(Icons.forum_outlined, '浏览已有问题', '$_project/issues'),
            ],
          );
          final supportCard = _AboutCard(
            title: '开源与支持',
            expandCard: sideBySide,
            children: [
              _link(Icons.balance_rounded, 'MIT 许可证', '$_releaseDocs/LICENSE'),
              _link(
                Icons.library_books_outlined,
                '第三方许可',
                '$_releaseDocs/THIRD_PARTY_LICENSES.md',
              ),
              _link(Icons.favorite_border_rounded, '致谢', '$_releaseDocs/README.md'),
              _AboutAction(
                icon: Icons.monitor_heart_outlined,
                label: '运行诊断摘要',
                onPressed: onOpenDiagnostics,
              ),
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

class _VersionLabel extends StatefulWidget {
  const _VersionLabel();

  @override
  State<_VersionLabel> createState() => _VersionLabelState();
}

class _VersionLabelState extends State<_VersionLabel> {
  static const _version = 'v$kAppVersion';
  Timer? _reset;
  bool _copied = false;
  bool _copying = false;

  Future<void> _copy() async {
    if (_copying) return;
    _reset?.cancel();
    setState(() {
      _copying = true;
      _copied = false;
    });
    try {
      await Clipboard.setData(const ClipboardData(text: _version));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('复制版本号失败')),
      );
      return;
    } finally {
      if (mounted) setState(() => _copying = false);
    }
    if (!mounted) return;
    setState(() => _copied = true);
    _reset = Timer(const Duration(milliseconds: 1500), () {
      setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      const SizedBox(width: 32),
      Flexible(
        child: Text(
          _version,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: VelaAppearanceScope.of(context).textSecondaryColor),
        ),
      ),
      SizedBox.square(
        dimension: 32,
        child: IconButton(
          key: const ValueKey('about-copy-version'),
          onPressed: _copying ? null : _copy,
          padding: EdgeInsets.zero,
          color: _copied ? VelaAppearanceScope.of(context).focusRingColor : VelaAppearanceScope.of(context).textSecondaryColor,
          icon: Icon(
            _copied ? Icons.check_rounded : Icons.content_copy_rounded,
            size: 15,
            semanticLabel: _copied ? '已复制' : '复制版本号',
          ),
        ),
      ),
    ],
  );
}

class _AboutShortcut extends StatefulWidget {
  const _AboutShortcut({
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final Key buttonKey;
  final IconData icon;
  final String label;
  final Future<void>? Function() onPressed;

  @override
  State<_AboutShortcut> createState() => _AboutShortcutState();
}

class _AboutShortcutState extends State<_AboutShortcut> {
  bool _busy = false;

  Future<void> _activate() async {
    if (_busy) return;
    try {
      final pending = widget.onPressed();
      if (pending == null) return;
      setState(() => _busy = true);
      await pending;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('操作未完成，请重试')),
        );
      }
    } finally {
      if (mounted && _busy) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final color = WidgetStateProperty.resolveWith<Color>((states) {
      if (states.contains(WidgetState.disabled)) return tokens.textDisabledColor;
      return states.contains(WidgetState.hovered) || states.contains(WidgetState.focused)
          ? tokens.focusRingColor
          : tokens.textSecondaryColor;
    });
    return TextButton(
      key: widget.buttonKey,
      onPressed: _busy ? null : _activate,
      style: TextButton.styleFrom(
        textStyle: Theme.of(context).textTheme.titleSmall,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        animationDuration: controlCenterDuration(tokens, kThemeChangeDuration),
      ).copyWith(foregroundColor: color, iconColor: color),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(widget.icon, size: 18),
          const SizedBox(width: 6),
          Flexible(child: Text(widget.label, textAlign: TextAlign.center)),
        ],
      ),
    );
  }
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
    required this.icon,
    required this.label,
    required this.onPressed,
    this.external = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool external;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: tokens.isLight ? tokens.textPrimaryColor : tokens.playbackForeground,
        textStyle: Theme.of(context).textTheme.titleSmall,
        minimumSize: const Size(0, 48),
        visualDensity: VisualDensity.standard,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        shape: const RoundedRectangleBorder(),
        animationDuration: controlCenterDuration(tokens, kThemeChangeDuration),
      ).copyWith(
        iconColor: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused)
              ? tokens.focusRingColor
              : tokens.isLight
                  ? tokens.iconMutedColor
                  : tokens.playbackForeground.withAlpha(138);
        }),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 12),
          Expanded(child: Text(label)),
          Icon(
            external ? Icons.open_in_new_rounded : Icons.chevron_right_rounded,
            size: 16,
          ),
        ],
      ),
    );
  }
}
