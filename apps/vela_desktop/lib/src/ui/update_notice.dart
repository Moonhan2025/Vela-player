import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/app_version.dart';
import '../app/release_update_check.dart';
import 'vela_micro_widgets.dart';

/// Header of the notice: one compact indicator on the title bar plus a modal.
const Color _kUpdateAccent = Color(0xFFFB7299);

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
    return VelaTooltip(
      message: '发现新版本 ${release.tagName}',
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
                const Icon(
                  Icons.system_update_alt_rounded,
                  size: 15,
                  color: Color(0xCCFB7299),
                ),
                Positioned(
                  top: 9,
                  right: 9,
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(
                      color: _kUpdateAccent,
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

/// One-shot modal with the release page link. No download happens here.
Future<void> showUpdateNoticeDialog(
  BuildContext context,
  VelaReleaseInfo release,
) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) {
      return AlertDialog(
        backgroundColor: const Color(0xFF16181D),
        title: const Text(
          '发现新版本',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('当前版本：$kAppVersion'),
            const SizedBox(height: 4),
            Text('最新版本：${release.tagName}'),
            const SizedBox(height: 12),
            const Text(
              'Vela 不会静默自动更新。前往下载会在系统浏览器中打开 GitHub '
              'Release 页面，由你自行下载安装包。',
              style: TextStyle(fontSize: 12, color: Colors.white70),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('稍后'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: _kUpdateAccent),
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
            child: const Text('前往下载'),
          ),
        ],
      );
    },
  );
}
