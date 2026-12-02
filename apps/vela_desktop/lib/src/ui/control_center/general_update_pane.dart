import 'dart:async';

import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/app_settings_store.dart';
import '../../app/app_version.dart';
import '../../app/release_update_check.dart';
import '../../update/vela_self_update_controller.dart';
import 'control_center_widgets.dart';

class GeneralUpdatePane extends StatefulWidget {
  const GeneralUpdatePane({
    super.key,
    this.controller,
    this.checker,
    this.pickPackage,
    this.currentVersion = kAppVersion,
    this.channel = kAppReleaseChannel,
  });

  final VelaSelfUpdateController? controller;
  final ReleaseUpdateChecker? checker;
  final Future<String?> Function()? pickPackage;
  final String currentVersion;
  final String channel;

  @override
  State<GeneralUpdatePane> createState() => _GeneralUpdatePaneState();
}

class _GeneralUpdatePaneState extends State<GeneralUpdatePane> {
  VelaSelfUpdateController? _ownedController;
  VelaSelfUpdateController get _update => widget.controller ?? _ownedController!;

  @override
  void initState() {
    super.initState();
    if (widget.controller == null) {
      _ownedController = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: widget.checker ?? ReleaseUpdateChecker(currentVersion: widget.currentVersion),
      );
    }
    unawaited(_update.load());
  }

  @override
  void dispose() {
    _ownedController?.dispose();
    super.dispose();
  }

  Future<void> _import() async {
    final pick = widget.pickPackage;
    final path = pick == null
        ? (await openFile(acceptedTypeGroups: const [
            XTypeGroup(label: 'Vela 更新包', extensions: ['exe', 'zip']),
          ]))?.path
        : await pick();
    if (mounted && path != null) await _update.importPackage(path);
  }

  Future<void> _apply() async {
    if (!_update.needsLocalConfirmation) {
      await _update.apply();
      return;
    }
    final digest = _update.progress.value.actualSha256!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('确认使用本地更新包'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('没有适用的旁侧校验记录。确认包的来源和以下实算 SHA-256 后继续。'),
            const SizedBox(height: 12),
            SelectableText(digest),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('general-confirm-local-update'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认并重启安装'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await _update.apply(confirmedSha256: digest);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_update.channel, _update.progress]),
    builder: (context, _) {
      final progress = _update.progress.value;
      final channel = _update.channel.value;
      final release = _update.release;
      final busy = switch (progress.phase) {
        UpdatePhase.checking || UpdatePhase.downloading || UpdatePhase.verifying ||
        UpdatePhase.staging || UpdatePhase.applying => true,
        _ => false,
      };
      return ControlCenterPanelBody(
        key: const ValueKey<String>('control-center-general-pane'),
        children: [
          const ControlCenterPaneHeader(
            icon: Icons.system_update_alt_rounded,
            title: '常规与更新',
            subtitle: '检查发布版本，或导入本地安装包。',
            iconColor: kControlCenterBlue,
          ),
          const SizedBox(height: 14),
          const ControlCenterSectionTitle(title: '版本'),
          ControlCenterCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ControlCenterKeyValue(
                  label: '当前版本', value: widget.currentVersion,
                  highlight: true, monospace: true,
                ),
                ControlCenterKeyValue(
                  label: '发布渠道', value: widget.channel, monospace: true,
                ),
                Material(
                  type: MaterialType.transparency,
                  child: SwitchListTile(
                    key: const ValueKey('general-prerelease-channel'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('接收实验性版本（Pre-release / RC / Beta）'),
                    value: channel == UpdateChannel.prerelease,
                    onChanged: busy ? null : (enabled) => unawaited(
                      _update.setChannel(enabled ? UpdateChannel.prerelease : UpdateChannel.stable),
                    ),
                  ),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey<String>('general-check-update'),
                      onPressed: busy ? null : () => unawaited(_update.check()),
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      label: const Text('检查更新'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('general-import-update'),
                      onPressed: busy ? null : () => unawaited(_import()),
                      child: const Text('导入本地 .exe / .zip'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (progress.phase != UpdatePhase.idle) ...[
            const SizedBox(height: 14),
            ControlCenterCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (release != null && progress.origin == UpdatePackageOrigin.remoteRelease) ...[
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '发现新版本 ${release.version}（${release.tagName}）',
                          key: const ValueKey<String>('general-update-available'),
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        Chip(
                          label: Text(release.isPrerelease ? '实验性版本' : '稳定版'),
                          visualDensity: VisualDensity.compact,
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(child: SelectableText(release.htmlUrl)),
                        IconButton(
                          key: const ValueKey<String>('general-copy-release-link'),
                          tooltip: '复制发布页链接',
                          icon: const Icon(Icons.content_copy_rounded, size: 14),
                          onPressed: () => unawaited(
                            Clipboard.setData(ClipboardData(text: release.htmlUrl)),
                          ),
                        ),
                      ],
                    ),
                  ],
                  _UpdateStatus(progress: progress),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (progress.phase == UpdatePhase.available)
                        FilledButton(
                          key: const ValueKey('general-download-update'),
                          onPressed: () => unawaited(_update.download()),
                          child: const Text('下载更新'),
                        ),
                      if (progress.phase == UpdatePhase.downloading || progress.phase == UpdatePhase.verifying)
                        OutlinedButton(
                          key: const ValueKey('general-cancel-update'),
                          onPressed: _update.cancel,
                          child: const Text('取消'),
                        ),
                      if (progress.canRetry)
                        OutlinedButton(
                          key: const ValueKey('general-retry-update'),
                          onPressed: () => unawaited(_update.retry()),
                          child: const Text('重试'),
                        ),
                      if (progress.phase == UpdatePhase.readyToApply)
                        FilledButton(
                          key: const ValueKey('general-apply-update'),
                          onPressed: () => unawaited(_apply()),
                          child: Text(_update.needsLocalConfirmation ? '确认后重启安装' : '立即重启安装'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          const ControlCenterSectionTitle(title: '关于'),
          const ControlCenterCard(
            child: Text(
              'Vela · 片源无关 × 弹幕永存 × 画质越级\n'
              'v0.8.0 起引入「NVIDIA AI 增强（AJI 原生加速）」控制中心基座：'
              'BYOR 自备运行时导入、软硬件预检与 S0–S3 档位；'
              '下载器与真 engine 构建留待后续里程碑。',
              style: TextStyle(color: Colors.white54, fontSize: 11, height: 1.6),
            ),
          ),
        ],
      );
    },
  );
}

class _UpdateStatus extends StatelessWidget {
  const _UpdateStatus({required this.progress});
  final UpdateProgressSnapshot progress;

  @override
  Widget build(BuildContext context) {
    final phase = progress.phase;
    final message = switch (phase) {
      UpdatePhase.idle || UpdatePhase.available => '',
      UpdatePhase.checking => '正在检查更新…',
      UpdatePhase.upToDate => '当前版本已是最新。',
      UpdatePhase.downloading => '正在下载更新…',
      UpdatePhase.verifying => '正在计算 SHA-256…',
      UpdatePhase.staging => '正在解压并检查便携包…',
      UpdatePhase.readyToApply => '更新包已就绪。',
      UpdatePhase.applying => '正在关闭播放器并交接更新…',
      UpdatePhase.failed => progress.errorMessage ?? '更新失败。',
    };
    final digest = progress.actualSha256;
    final total = progress.totalBytes;
    final downloaded = progress.receivedBytes;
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
                ? const TextStyle(color: kControlCenterDanger)
                : null,
          ),
        if (progress.installMode case final mode?)
          Text(mode == UpdateInstallMode.installer ? '安装版' : '便携版'),
        if (phase == UpdatePhase.downloading) ...[
          const SizedBox(height: 6),
          LinearProgressIndicator(
            key: const ValueKey('general-update-progress'),
            value: total == null || total <= 0 ? null : (downloaded / total).clamp(0, 1),
          ),
          if (total != null) Text('$downloaded / $total 字节'),
        ],
        if (digest != null) ...[
          const SizedBox(height: 6),
          Text(switch (progress.expectedSha256) {
            null => '实算 SHA-256，需确认来源',
            final expected when expected == digest => 'SHA-256 校验通过',
            _ => 'SHA-256 校验失败，以下为实算值',
          }),
          SelectableText(digest),
        ],
      ],
    );
  }
}
