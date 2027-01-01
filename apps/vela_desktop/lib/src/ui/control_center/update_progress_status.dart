// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';
import 'download_route_picker.dart';

String updateDownloadLabel(UpdateDownloadStep? step) => switch (step) {
  UpdateDownloadStep.manifest => '正在获取校验清单',
  UpdateDownloadStep.sampling => '正在检查候选线路',
  UpdateDownloadStep.transfer || null => '正在下载更新',
};

class UpdateProgressStatus extends StatelessWidget {
  const UpdateProgressStatus({super.key, required this.progress});
  final UpdateProgressSnapshot progress;

  @override
  Widget build(BuildContext context) {
    final phase = progress.phase;
    final message = switch (phase) {
      UpdatePhase.idle || UpdatePhase.available => '',
      UpdatePhase.checking => '正在检查更新…',
      UpdatePhase.upToDate => '当前版本已是最新',
      UpdatePhase.downloading => '${updateDownloadLabel(progress.downloadStep)}…',
      UpdatePhase.paused => '下载已暂停',
      UpdatePhase.verifying => '正在计算 SHA-256…',
      UpdatePhase.staging => '正在解压并检查便携包…',
      UpdatePhase.readyToApply => '更新包已就绪',
      UpdatePhase.applying => '正在关闭播放器并交接更新…',
      UpdatePhase.failed => progress.errorMessage ?? '更新失败',
    };
    final digest = progress.actualSha256;
    final total = progress.totalBytes;
    final downloaded = progress.receivedBytes;
    final fraction = total == null || total <= 0 ? null : (downloaded / total).clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (message.isNotEmpty)
          Text(
            message,
            key: phase == UpdatePhase.upToDate
                ? const ValueKey<String>('general-update-none')
                : phase == UpdatePhase.failed
                    ? const ValueKey<String>('general-update-error')
                    : null,
            style: phase == UpdatePhase.failed
                ? TextStyle(color: VelaAppearanceScope.of(context).statusFg(kControlCenterDanger))
                : null,
          ),
        if (progress.source case final source?)
          Text('下载来源 · ${source.label}', key: const ValueKey('update-source-hit')),
        if (progress.installMode case final mode?)
          Text(mode == UpdateInstallMode.installer ? '安装版' : '便携版'),
        if (phase == UpdatePhase.paused)
          Text(formatTransferBytes(downloaded)),
        if (phase == UpdatePhase.downloading &&
            (progress.downloadStep == null || progress.downloadStep == UpdateDownloadStep.transfer)) ...[
          if (showControlCenterProgress(context, fraction)) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(
              key: const ValueKey('general-update-progress'),
              value: fraction,
            ),
            const SizedBox(height: 4),
          ],
          Text(
            formatDownloadProgress(
              receivedBytes: downloaded,
              totalBytes: total,
              bytesPerSecond: progress.bytesPerSecond,
            ),
            key: const ValueKey('general-update-download-stats'),
            style: controlCenterTextTheme(context).bodySmall,
          ),
          if (progress.route case final route? when route.index >= 0) ...[
            const SizedBox(height: 6),
            DownloadRoutePicker(notice: route),
          ],
        ],
        if (digest != null) ...[
          const SizedBox(height: 6),
          Text(switch (progress.expectedSha256) {
            null => '缺少 SHA256SUMS.txt，无法安装',
            final expected when expected == digest => 'SHA-256 校验通过',
            _ => 'SHA-256 校验失败',
          }),
        ],
      ],
    );
  }
}
