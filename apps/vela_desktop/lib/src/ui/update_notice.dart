import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../app/release_update_check.dart';
import 'appearance_tokens_ext.dart';
import 'vela_micro_widgets.dart';

String _versionTag(String tag) => tag.startsWith('v') ? tag : 'v$tag';

/// Opens [url] in the system browser.
///
/// The URL must already be a validated GitHub release page of this repository;
/// it is passed as a single argv element and never concatenated into a shell
/// string. Returns `false` when the URL is rejected or the launch fails.
Future<bool> openTrustedReleaseUrl(String url) async {
  if (!isLaunchableReleaseUrl(url)) return false;
  try {
    if (Platform.isWindows) {
      await Process.start('cmd', <String>[
        '/c',
        'start',
        '',
        url,
      ], runInShell: false);
    } else if (Platform.isMacOS) {
      await Process.start('open', <String>[url], runInShell: false);
    } else if (Platform.isLinux) {
      await Process.start('xdg-open', <String>[url], runInShell: false);
    } else {
      return false;
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Tiny pill shown in the title bar action cluster once a newer release is
/// known. It never animates by itself, so it costs nothing while idle.
class UpdateNoticeBadge extends StatelessWidget {
  const UpdateNoticeBadge({
    super.key,
    required this.release,
    required this.onTap,
  });

  final VelaReleaseInfo release;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return VelaTooltip(
      message: '发现新版本 ${_versionTag(release.tagName)}',
      preferBelow: true,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Stack(
              alignment: Alignment.center,
              children: <Widget>[
                Icon(
                  Icons.system_update_alt_rounded,
                  size: 15,
                  color: accent.withAlpha(0xCC),
                ),
                Positioned(
                  top: 9,
                  right: 9,
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the control center or the release page from a new version notice.
Future<void> showUpdateNoticeDialog(
  BuildContext context,
  VelaReleaseInfo release, {
  VoidCallback? onOpenInAppUpdate,
}) {
  final tokens = VelaAppearanceScope.of(context);
  final primaryStyle = FilledButton.styleFrom(
    backgroundColor: tokens.accentColor,
    foregroundColor: Colors.black,
    shape: const RoundedRectangleBorder(
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
    ),
    textStyle: const TextStyle(fontSize: VelaTypographyTokens.label),
  );
  return showDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) {
      return AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: const Text(
          '发现新版本',
          style: TextStyle(
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w600,
          ),
        ),
        contentTextStyle: const TextStyle(
          fontSize: VelaTypographyTokens.body,
          color: Colors.white70,
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('当前版本：${_versionTag(kAppVersion)}'),
            const SizedBox(height: 4),
            Text('最新版本：${_versionTag(release.tagName)}'),
            const SizedBox(height: 12),
            const Text(
              '可在控制中心「更新与诊断」下载并更新，也可前往 GitHub 发布页手动获取安装包。',
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.white70),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('稍后'),
          ),
          FilledButton(
            style: onOpenInAppUpdate == null
                ? primaryStyle
                : FilledButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: tokens.insetSurfaceColor,
                    side: BorderSide(color: tokens.hairlineBorderColor),
                    shape: const RoundedRectangleBorder(
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    ),
                    textStyle: const TextStyle(fontSize: VelaTypographyTokens.label),
                  ),
            onPressed: () async {
              final messenger = ScaffoldMessenger.maybeOf(dialogContext);
              final opened = await openTrustedReleaseUrl(release.htmlUrl);
              if (!opened) {
                messenger?.showSnackBar(
                  const SnackBar(content: Text('无法打开浏览器，请手动访问 Release 页面。')),
                );
              }
              if (dialogContext.mounted) {
                Navigator.of(dialogContext).pop();
              }
            },
            child: const Text('前往发布页'),
          ),
          if (onOpenInAppUpdate != null)
            FilledButton(
              style: primaryStyle,
              onPressed: () {
                Navigator.of(dialogContext).pop();
                onOpenInAppUpdate();
              },
              child: const Text('应用内更新'),
            ),
        ],
      );
    },
  );
}
